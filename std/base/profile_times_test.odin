package base

import "core:math"
import "core:testing"

@(test)
profile_times_keep_the_first_worst_index_before_sorting :: proc(t:^testing.T) {
    for n in ([]int{1,2,3,19,20,21,99,100,101}) {
        times:[101]f64
        for &v,i in times[:n] {v=f64(n-i)}
        s:=profile_times(times[:n])
        testing.expect_value(t,s.worst,0)
        testing.expect_value(t,s.min,1)
        testing.expect_value(t,s.max,f64(n))
        testing.expect_value(t,s.p50,f64((n+1)/2))
        testing.expect_value(t,s.p95,f64((95*n+99)/100))
        testing.expect_value(t,s.p99,f64((99*n+99)/100))
    }
    s:=profile_times({1000.0/60,16.67,16.67})
    testing.expect_value(t,s.over.frames,2)
    testing.expect_value(t,s.over.block_first,1)
    testing.expect_value(t,s.over.block_frames,2)
    testing.expect_value(t,s.over.block_ms,2*16.67)
    testing.expect_value(t,s.worst,1)
    for values in ([][]f64{nil,{0,-1},{math.nan_f64()},{max(f64),max(f64)}}) {
        testing.expect_value(t,profile_times(values).worst,-1)
    }
}
