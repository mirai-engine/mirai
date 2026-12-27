package core

@(require) import "core:log"
@(require) import "core:slice"
@(require) import "core:testing"
@(require) import "core:time"
@(require) import "mirai:std/jobs"
@(require) import mm "mirai:std/math"

when BENCH {

// mirai test --no-gpu core bench_transform -define:MIRAI_BENCH=true
// One common parent with N leaves, or N chains with the given number of links.
// Time only the fixed pass. Keep the same moving set between ticks.
@(test)
bench_transform :: proc(t:^testing.T) {
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=3})) {return}
    defer jobs.system_destroy(&js)
    for shape in ([]struct{n,depth:int}{{10_000,0},{50_000,0},{1024,16},{1024,32}}) {
        f:Hierarchy_Fixture
        if !test_world_init(t,&f) {return}
        defer test_world_destroy(&f)
        n,depth:=shape.n,shape.depth
        pose:=Transform{{1,2,3},mm.quat_axis_angle({0,1,0},0.2),{1,1,1}}
        wide:=depth==0
        root:=NONE
        if wide {
            root=create(&f.entities)
            add(&f.locals,root,pose)
        }
        for i in 0..<n {
            parent:=root
            for _ in 0..=depth {
                e:=create(&f.entities)
                add(&f.locals,e,pose)
                if parent!=NONE {add(&f.parents,e,Parent{parent,i32(i)})}
                parent=e
            }
        }
        test_world_settle(&f)
        fixture_propagate(&f,.Fixed)
        fixture_propagate(&f,.Fixed)
        if !testing.expect_value(t,count(&f.worlds),n*(depth+1)+int(wide)) {return}
        for percent in ([]int{1,50,100,0}) {
            if !wide && percent!=0 && percent!=100 {continue}
            samples:[31]time.Duration
            for pass in -3..<len(samples) {
                if percent==0 {
                    // Move just the common parent or the roots of all chains.
                    for row:=0;row<count(&f.locals);row+=depth+1 {
                        edit_dirty_at(&f.locals,row).position.x+=1
                        if wide {break}
                    }
                } else {
                    for row:=int(wide);row<count(&f.locals);row+=100/percent {
                        edit_dirty_at(&f.locals,row).position.x+=1
                    }
                }
                start:=time.tick_now()
                transforms_propagate(read(&f.locals),ref(&f.hierarchy),&f.worlds,
                                     &f.propagation,&f.jumps,{phase=.Fixed},&js)
                elapsed:=time.tick_since(start)
                if pass>=0 {samples[pass]=elapsed}
            }
            slice.sort(samples[:])
            log.infof("n=%d depth=%d dirty=%d%% (0=roots only) median=%.2f us",n,depth,
                      percent,f64(samples[len(samples)/2])/f64(time.Microsecond))
        }
    }
}

}
