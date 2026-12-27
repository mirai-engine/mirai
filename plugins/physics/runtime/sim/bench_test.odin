package mirai_physics

import "core:testing"
import "core:thread"
import "core:sync"
import "core:time"
import "core:fmt"
import "core:slice"
import cmath "core:math"

// Minimal fork-join pool behind the World_Desc.parallel_for interface, for tests and measurements.
// Workers spin for a moment between jobs before they sleep, as a job system does while a step runs.
@(private)
Test_Pool :: struct {
    threads:[MAX_WORKERS]^thread.Thread,
    infos:[MAX_WORKERS]Test_Pool_Worker,
    workers:int,
    generation:sync.Futex,
    running:int,
    quit:bool,
    next:int,
    count,grain:int,
    data:rawptr,
    body:proc(data:rawptr,first,last,worker:int),
}

@(private) Test_Pool_Worker :: struct {pool:^Test_Pool,index:int}

@(private)
test_pool_run :: proc(pool:^Test_Pool,worker:int) {
    for {
        chunk:=sync.atomic_add(&pool.next,1)
        first:=chunk*pool.grain
        if first>=pool.count {return}
        pool.body(pool.data,first,min(first+pool.grain,pool.count),worker)
    }
}

@(private)
test_pool_init :: proc(pool:^Test_Pool,workers:int) {
    pool.workers=workers
    for i in 1..<workers {
        pool.infos[i]={pool,i}
        pool.threads[i]=thread.create_and_start_with_data(&pool.infos[i],proc(data:rawptr) {
            info:=(^Test_Pool_Worker)(data)
            pool:=info.pool
            seen:=u32(0)
            for {
                spins:=0
                for u32(sync.atomic_load(&pool.generation))==seen {
                    if spins<20000 {
                        spins+=1
                        sync.cpu_relax()
                    } else {
                        sync.futex_wait(&pool.generation,seen)
                    }
                }
                seen+=1
                if pool.quit {break}
                test_pool_run(pool,info.index)
                sync.atomic_sub(&pool.running,1)
            }
        })
    }
}

@(private)
test_pool_wake :: proc(pool:^Test_Pool) {
    sync.atomic_store(&pool.running,pool.workers-1)
    sync.atomic_add(&pool.generation,sync.Futex(1))
    sync.futex_broadcast(&pool.generation)
}

@(private)
test_pool_destroy :: proc(pool:^Test_Pool) {
    pool.quit=true
    test_pool_wake(pool)
    for i in 1..<pool.workers {
        thread.join(pool.threads[i])
        thread.destroy(pool.threads[i])
    }
}

// Every worker takes part in every job, so a job never overlaps the next one.
@(private)
test_pool_parallel_for :: proc(count,grain:int,data:rawptr,body:proc(data:rawptr,first,last,worker:int)) {
    pool:=(^Test_Pool)(context.user_ptr)
    pool.count,pool.grain,pool.data,pool.body=count,max(grain,1),data,body
    sync.atomic_store(&pool.next,0)
    test_pool_wake(pool)
    test_pool_run(pool,0)
    for sync.atomic_load(&pool.running)>0 {sync.cpu_relax()}
}

@(private)
test_world_threaded :: proc(w:^World,pool:^Test_Pool,bodies,contacts,joints:int) -> bool {
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=bodies,bodies,contacts,joints
    desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=8,4,2,256
    if pool!=nil {
        desc.worker_count=pool.workers
        desc.parallel_for=test_pool_parallel_for
        desc.parallel_user=pool
    }
    return world_init(w,desc)
}

@(test)
worker_threads_and_lanes_without_avx2_give_the_same_result_as_one_thread :: proc(t:^testing.T) {
    for workers in ([2]int{4,8}) {
        pool:Test_Pool
        test_pool_init(&pool,workers)
        defer test_pool_destroy(&pool)
        a,b:World
        testing.expect(t,test_world_threaded(&a,nil,512,4096,64))
        testing.expect(t,test_world_threaded(&b,&pool,512,4096,64))
        b.step.avx2=false
        defer world_destroy(&a)
        defer world_destroy(&b)
        for w in ([2]^World{&a,&b}) {
            test_scene(w)
            for i in 0..<200 {test_body(w,Box{{0.3,0.3,0.3}},{f32(i%10)*0.7-3,5+f32(i/10)*0.7,f32(i%7)*0.7+3})}
            for i in 0..<60 {test_body(w,Sphere{0.3},{f32(i%6)*0.7-2,4+f32(i/6)*0.7,-4})}
            // Scalar joints, joint blocks and floor contacts in the last color.
            anchor:=test_anchor(w,{0,5,12})
            for i in 0..<22 {
                p:=Vec3{f32(i)-11,4,12}
                body:=test_body(w,Sphere{0.25},p)
                desc:=test_joint(w,.Spherical,anchor,body,p+{0,1,0})
                if i<5 {desc.angular[0].motion=.Locked}
                testing.expect(t,joint_create(w,desc)!={})
            }
        }
        for step in 0..<150 {
            test_scene_edit(&a,step)
            test_scene_edit(&b,step)
            world_step(&a,1.0/60)
            world_step(&b,1.0/60)
            if !test_same(t,&a,&b,"%v workers changed the result at step %v",workers,step) {return}
        }
        testing.expect(t,world_stats(&b).active_contacts>200)
    }
}

PHYSICS_BENCH :: #config(PHYSICS_BENCH,false)

@(private)
bench_pyramid :: proc(w:^World,base:int) {
    test_ground(w,{200,1,50})
    for row in 0..<base {
        for column in 0..<base-row {
            test_body(w,Box{{0.5,0.5,0.5}},{(f32(column)+0.5*f32(row)-0.5*f32(base))*1.02,0.5+f32(row),0})
        }
    }
}

@(private)
bench_spheres :: proc(w:^World,count:int) {
    mesh,_:=test_grid_mesh(w,96,120,proc(x,z:f32)->f32 {return 1.5*cmath.sin(0.15*x)*cmath.cos(0.12*z)+0.02*(x*x+z*z)})
    test_static_shape(w,mesh)
    side:=int(cmath.ceil(cmath.pow(f64(count),1.0/3)))
    for i in 0..<count {
        x,y,z:=i%side,i/side%side,i/(side*side)
        test_body(w,Sphere{0.25},{(f32(x)-0.5*f32(side))*0.9,12+f32(y)*0.9,(f32(z)-0.5*f32(side))*0.9})
    }
}

@(private)
bench_chains :: proc(w:^World,chains,links:int) {
    for chain in 0..<chains {
        origin:=Vec3{f32(chain%10)*1.5,30,f32(chain/10)*1.5}
        previous:=body_create(w,{type=.Static,position=origin})
        for link in 0..<links {
            body:=test_body(w,Capsule{0.08,0.17},origin+{0.25+f32(link)*0.5,0,0})
            body_set_transform(w,body,origin+{0.25+f32(link)*0.5,0,0},q_axis_angle({0,0,1},cmath.PI/2))
            desc:=test_joint(w,.Spherical,previous,body,origin+{f32(link)*0.5,0,0})
            joint_create(w,desc)
            previous=body
        }
    }
}

@(private) Bench_Scene :: enum {Pyramid_500,Pyramid_2000,Spheres_5000,Chains_2000,Ragdolls_100,Sleep_Piles}

// Step times of a measurement, with the stages of each step. The machine is shared: the median says what
// a step costs and the mean how much the neighbors took.
@(private) BENCH_STEPS :: 240
@(private) Bench_Times :: struct {count:int,step:[BENCH_STEPS]f64,stages:[6][BENCH_STEPS]f64}
@(private) Bench_Result :: struct {median,best,mean:f64,stages:[6]f64}

@(private)
bench_record :: proc(times:^Bench_Times,ms:f64,p:Profile) {
    if times.count>=BENCH_STEPS {return}
    times.step[times.count]=ms
    for value,i in ([6]f32{p.pairs,p.narrow_phase,p.prepare,p.solve,p.finalize,p.sleep}) {times.stages[i][times.count]=f64(value)}
    times.count+=1
}

@(private)
bench_result :: proc(times:^Bench_Times) -> (r:Bench_Result) {
    n:=times.count
    if n==0 {return}
    for value in times.step[:n] {r.mean+=value/f64(n)}
    slice.sort(times.step[:n])
    r.median,r.best=times.step[n/2],times.step[0]
    for &stage,i in times.stages {
        slice.sort(stage[:n])
        r.stages[i]=stage[n/2]
    }
    return
}

@(private)
bench_run :: proc(scene:Bench_Scene,pool:^Test_Pool,settle,measure:int) -> (result:Bench_Result,stats:Stats) {
    w:=new(World)
    defer free(w)
    if !test_world_threaded(w,pool,8192,65536,4096) {return}
    defer world_destroy(w)
    w.desc.sleep_disabled=scene!=.Sleep_Piles
    switch scene {
    case .Pyramid_500: bench_pyramid(w,31)
    case .Pyramid_2000: bench_pyramid(w,63)
    case .Spheres_5000: bench_spheres(w,5000)
    case .Chains_2000: bench_chains(w,100,20)
    case .Ragdolls_100: bench_ragdolls(w,100)
    case .Sleep_Piles: bench_sleep_piles(w)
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
bench_steps :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for scene in Bench_Scene {
        settle:=scene==.Spheres_5000?120:60
        single,stats:=bench_run(scene,nil,settle,BENCH_STEPS)
        multi,_:=bench_run(scene,&pool,settle,BENCH_STEPS)
        fmt.printfln("BENCH %v: 1 thread median %.3f ms (best %.3f, mean %.3f), 4 threads median %.3f (best %.3f, mean %.3f); bodies %v awake %v islands %v contacts %v (carried %v) constraints %v joints %v colors %v overflow %v",
            scene,single.median,single.best,single.mean,multi.median,multi.best,multi.mean,stats.bodies,stats.awake_bodies,stats.islands,stats.active_contacts,stats.carried_contacts,stats.constraints,stats.joints,stats.colors,stats.overflow_constraints)
        fmt.printfln("BENCH   median stages on 1 thread: pairs %.3f narrow %.3f prepare %.3f solve %.3f finalize %.3f sleep %.3f; on 4: narrow %.3f prepare %.3f solve %.3f",
            single.stages[0],single.stages[1],single.stages[2],single.stages[3],single.stages[4],single.stages[5],multi.stages[1],multi.stages[2],multi.stages[3])
    }
}

@(test)
bench_snapshot :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    w,kept:=new(World),new(World)
    defer free(w)
    defer free(kept)
    testing.expect(t,test_world_threaded(w,nil,8192,65536,4096))
    defer world_destroy(w)
    defer world_destroy(kept)
    w.desc.sleep_disabled=true
    bench_pyramid(w,63)
    for _ in 0..<60 {world_step(w,1.0/60)}
    testing.expect(t,world_kept_init(kept,w,context.allocator))
    ROUNDS :: 200
    size:int
    whole,ticked,back:time.Duration
    for _ in 0..<ROUNDS {
        kept.lineage=0
        start:=time.tick_now()
        size,_=world_state_copy(kept,w)
        whole+=time.tick_since(start)
        world_step(w,1.0/60)
        start=time.tick_now()
        world_state_copy(kept,w)
        ticked+=time.tick_since(start)
        world_step(w,1.0/60)
        start=time.tick_now()
        world_state_copy(w,kept)
        back+=time.tick_since(start)
    }
    start:=time.tick_now()
    hash:u64
    for _ in 0..<ROUNDS {hash~=world_hash(w)}
    hashing:=time.duration_milliseconds(time.tick_since(start))/ROUNDS
    stats:=world_stats(w)
    fmt.printfln("BENCH state copy of %v bodies, %v contacts, all awake: whole %v bytes %.4f ms, after a step %.4f ms, back %.4f ms, hash %.4f ms",
        stats.bodies,stats.contacts,size,time.duration_milliseconds(whole)/ROUNDS,time.duration_milliseconds(ticked)/ROUNDS,time.duration_milliseconds(back)/ROUNDS,hashing)
    // 1000 bodies asleep and 10 falling: what a predicted tick copies.
    sleepers,copy:World
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=1100,1100,4096,0
    testing.expect(t,world_init(&sleepers,desc))
    defer world_destroy(&sleepers)
    defer world_destroy(&copy)
    full,moving,still:=test_sleepers(&sleepers,&copy)
    fmt.printfln("BENCH state copy of 1000 bodies asleep: whole %v bytes, a tick with 10 falling %v bytes, a tick with all at rest %v bytes",full,moving,still)
}

// The spectral waves of the physics (fluid_spectrum.odin): the grids of a step, the measure of a spectrum, the
// modes of a grid, and the surface over a place (Newton on the grids).
@(test)
bench_spectrum :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    s:=Fluid_Spectrum{wind={11,4},amplitude=1,fetch=5e4,peak_enhancement=3.3,cutoff=0.02,repeat=200,choppiness=0.8,seed=7}
    best :: proc(start:time.Tick,best:^f64,count:int) {
        ms:=time.duration_milliseconds(time.tick_since(start))/f64(count)
        if best^==0 || ms<best^ {best^=ms}
    }
    measure,modes,evaluate,query:f64
    for _ in 0..<5 {
        start:=time.tick_now()
        s.sigma=spectrum_measure(&s)
        best(start,&measure,1)
    }
    g:Spectrum_Grid
    if !spectrum_grid_make(&g,context.allocator) {return}
    defer spectrum_grid_free(&g,context.allocator)
    for _ in 0..<5 {
        start:=time.tick_now()
        spectrum_grid_modes(&g,&s)
        best(start,&modes,1)
    }
    STEPS :: 60
    for round in 0..<5 {
        start:=time.tick_now()
        for step in 0..<STEPS {spectrum_grid_evaluate(&g,&s,f64(round*STEPS+step)/60)}
        best(start,&evaluate,STEPS)
    }
    QUERIES :: 10000
    sink:f32
    for _ in 0..<5 {
        start:=time.tick_now()
        for q in 0..<QUERIES {
            h,_:=spectrum_surface(&g,&s,f64(q%100)*1.7,f64(q/100)*2.3)
            sink+=h
        }
        best(start,&query,QUERIES)
    }
    fmt.printfln("BENCH spectrum: measure %.3f ms, modes of the grid %.3f ms, grid of a step %.3f ms (%d cascades x 4 transforms of %d^2), surface query %.3f us (check %v)",
        measure,modes,evaluate,SPECTRUM_CASCADES,SPECTRUM_CPU,query*1000,sink)
}

// How far the surface the physics feels is from the drawn one: at random places, the fields of the grids of
// the physics (the modes |n|, |m| < keep of each cascade, sampled bilinearly) against every mode the GPU
// draws summed exactly, and against the kept modes summed exactly (the error of sampling alone), each as a
// share of the root mean square of the drawn field. .agents/skills/mirai-world/references/oceanography.md has the results.
@(test)
bench_spectrum_fidelity :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    s:=Fluid_Spectrum{wind={11,4},amplitude=1,fetch=5e4,peak_enhancement=3.3,cutoff=0.02,repeat=200,choppiness=0,seed=7}
    s.sigma=spectrum_measure(&s)
    Mode :: struct {k:[2]f64,h0,hm:complex128,q:f32,cpu:int} // cpu: largest |n|,|m| on its cascade
    modes:[dynamic]Mode
    defer delete(modes)
    for c in 0..<SPECTRUM_CASCADES {
        for m in -SPECTRUM_SIZE/2+1..<SPECTRUM_SIZE/2 {
            for n in -SPECTRUM_SIZE/2+1..<SPECTRUM_SIZE/2 {
                mode:=spectrum_mode(&s,c,n,m)
                if mode.h0==0 && mode.h0_minus==0 {continue}
                append(&modes,Mode{{f64(mode.k.x),f64(mode.k.y)},complex(f64(mode.h0.x),f64(mode.h0.y)),complex(f64(mode.h0_minus.x),f64(mode.h0_minus.y)),mode.q,max(abs(n),abs(m))})
            }
        }
    }
    time:=37.0
    turn:=time/f64(s.repeat);turn-=cmath.floor(turn)
    g:Spectrum_Grid
    testing.expect(t,spectrum_grid_make(&g,context.allocator))
    defer spectrum_grid_free(&g,context.allocator)
    POINTS :: 400
    for keep in ([]int{SPECTRUM_CPU_MODES}) {
        spectrum_grid_modes(&g,&s)
        for &mode,i in g.modes {
            j:=(i/SPECTRUM_CPU)%SPECTRUM_CPU;n,m:=spectrum_index(i%SPECTRUM_CPU,SPECTRUM_CPU),spectrum_index(j,SPECTRUM_CPU)
            if abs(n)>=keep || abs(m)>=keep {mode.h0,mode.h0_minus={},{}}
        }
        spectrum_grid_evaluate(&g,&s,time)
        rng:u64=12345
        next :: proc(r:^u64) -> f64 {r^=r^*6364136223846793005+1442695040888963407;return f64(r^>>11)/f64(1<<53)}
        e_h,e_s,e_hk,e_sk,v_h,v_s:f64
        for _ in 0..<POINTS {
            x,z:=1000*next(&rng),1000*next(&rng)
            h,hx,hz,hk,hxk,hzk:f64
            for mode in modes {
                p:=spectrum_phase(mode.q,turn)
                e:=complex(cmath.cos(p),cmath.sin(p))
                a:=(mode.h0*e+mode.hm*conj(e))*complex(f64(spectrum_gain(&s)),0)
                w:=a*complex(cmath.cos(mode.k.x*x+mode.k.y*z),cmath.sin(mode.k.x*x+mode.k.y*z))
                re,im:=real(w),imag(w)
                h+=re;hx+=-im*mode.k.x;hz+=-im*mode.k.y
                if mode.cpu<keep {hk+=re;hxk+=-im*mode.k.x;hzk+=-im*mode.k.y}
            }
            v:=spectrum_fields_at(&g,x,z,spectrum_gain(&s))
            e_h+=(f64(v[0])-h)*(f64(v[0])-h)
            e_s+=(f64(v[3])-hx)*(f64(v[3])-hx)+(f64(v[4])-hz)*(f64(v[4])-hz)
            e_hk+=(f64(v[0])-hk)*(f64(v[0])-hk)
            e_sk+=(f64(v[3])-hxk)*(f64(v[3])-hxk)+(f64(v[4])-hzk)*(f64(v[4])-hzk)
            v_h+=h*h;v_s+=hx*hx+hz*hz
        }
        fmt.printfln("BENCH spectrum fidelity, grid of %d, keep |n|<%2d: vs drawn: height %.3f, slope %.3f of their rms | vs the same modes exactly (sampling only): height %.3f, slope %.3f | drawn rms height %.3f m, slope %.3f",
            SPECTRUM_CPU,keep,cmath.sqrt(e_h/v_h),cmath.sqrt(e_s/v_s),cmath.sqrt(e_hk/v_h),cmath.sqrt(e_sk/v_s),cmath.sqrt(v_h/POINTS),cmath.sqrt(v_s/POINTS))
    }
}
