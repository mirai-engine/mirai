package navigation

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:std/jobs"
import mm "mirai:std/math"

// -define:NAV_SCHOOL_BENCH=1 for ORCA, 2 for schools. Time avoidance on four workers.
// Integrate the chosen velocities at 60 Hz. Every fish keeps its own desired heading.
@(test)
bench_school_3d :: proc(t:^testing.T) {
    MODE :: #config(NAV_SCHOOL_BENCH,0)
    if MODE==0 {return}
    if !testing.expect(t,MODE==1 || MODE==2) {return}
    COUNT :: 10_000
    TICKS :: 60
    DT :: f32(1.0/60)
    RADIUS :: f32(0.2)
    f:=nav_fixture(t,3)
    if !testing.expect_value(t,jobs.worker_count(&f.app.jobs),4) {return}
    for _ in 0..<COUNT {
        core.add(&f.paths,core.create(&f.entities),Nav_Path{state=.Moving})
    }
    nav_test_settle(f)
    if !testing.expect_value(t,len(f.paths.entities),COUNT) ||
       !testing.expect(t,agents_scratch_ready(&f.run,COUNT)) ||
       !testing.expect(t,core.table_edit_reserve(&f.paths,COUNT)) {return}
    if MODE==2 && !testing.expect(t,school_reserve(&f.run,COUNT)) {return}
    rng:=mm.rng_make(2026)
    desired:=make([]mm.Vec3,COUNT)
    defer delete(desired)
    for e,i in f.paths.entities {
        point:=mm.Vec3{f32(i%25)-12,f32(i/25%16)-7.5,f32(i/400)-12}
        point=point*0.55+mm.random_in_sphere(&rng)*0.05
        desired[i]=mm.random_in_cone(&rng,{1,0,0},0.18)*2
        append(&f.run.near,Near{
            entity=e,position=point,velocity=desired[i],radius=RADIUS,height=2*RADIUS,
            flies=true,avoids=true,school=MODE==2,path_row=i+1,
        })
    }
    elapsed:time.Duration
    for _ in 0..<TICKS {
        for &p,i in f.paths.values {p.velocity=desired[i]}
        start:=time.tick_now()
        agents_avoid(&f.nav,&f.run,&f.paths,nil,DT,&f.problems,&f.app.jobs)
        elapsed+=time.tick_since(start)
        for &n,i in f.run.near {
            n.velocity=f.paths.values[i].velocity
            n.position+=n.velocity*DT
        }
    }
    if !testing.expect_value(t,f.problems.count,0) {return}

    // Exact final distances, independent of either spatial index. Count each pair once.
    center:mm.Vec3
    for n in f.run.near {center+=n.position}
    center/=COUNT
    nearest:=make([]f32,COUNT)
    defer delete(nearest)
    for &d in nearest {d=max(f32)}
    spread,spacing:f64
    pairs:=0
    for n,i in f.run.near {
        spread+=f64(linalg.length2(n.position-center))
        for other,j in f.run.near[:i] {
            d2:=linalg.length2(n.position-other.position)
            nearest[i]=min(nearest[i],d2)
            nearest[j]=min(nearest[j],d2)
            if d2<4*RADIUS*RADIUS {pairs+=1}
        }
    }
    for d in nearest {spacing+=f64(math.sqrt(d))}
    fmt.printf("school mode=%d fish=%d ticks=%d ms/tick=%.4f rms_m=%.4f nearest_m=%.4f overlaps=%d\n",
        MODE,COUNT,TICKS,f64(elapsed)/f64(time.Millisecond)/TICKS,
        math.sqrt(spread/COUNT),spacing/COUNT,pairs)
}
