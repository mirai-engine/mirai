package geom

import "core:math"
import "core:testing"

// A lattice eight cells apart of a ball whose field stops four cells from its
// surface, widened to thirty-two: near the distance to the ball everywhere, and
// a box of it widened with the points around it alone comes out as in the whole.
@(test)
distances_widen_to_those_of_the_shape_and_a_part_is_that_of_the_whole :: proc(t:^testing.T) {
    N :: 40
    STEP,NARROW,WIDE :: f32(8),f32(4),f32(32)
    values,narrow,room:=make([]f32,N*N*N),make([]f32,N*N*N),make([]f32,2*N*N*N)
    defer delete(values);defer delete(narrow);defer delete(room)
    ball :: proc "contextless" (p:[3]int) -> f32 {
        d:=[3]f32{f32(p.x),f32(p.y),f32(p.z)}*STEP-{151.3,158.1,149.7}
        return math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)-83.7
    }
    for z in 0..<N {for y in 0..<N {for x in 0..<N {narrow[x+N*(y+N*z)]=clamp(ball({x,y,z}),-NARROW,NARROW)}}}
    copy(values,narrow)
    distances_widen(values,N,0,N-1,STEP,NARROW,WIDE,room)
    worst:=f32(0)
    for z in 0..<N {for y in 0..<N {for x in 0..<N {
        at:=x+N*(y+N*z)
        if abs(narrow[at])<NARROW {testing.expect_value(t,values[at],narrow[at])}
        testing.expect(t,(values[at]<0)==(narrow[at]<0) && abs(values[at])<=WIDE)
        testing.expect_value(t,clamp(values[at],-NARROW,NARROW),narrow[at])
        worst=max(worst,abs(values[at]-clamp(ball({x,y,z}),-WIDE,WIDE)))
    }}}
    testing.expectf(t,worst<STEP*0.5,"%v away from the ball",worst)
    REACH :: DISTANCE_STEPS
    low,high:=[3]int{12,3,20},[3]int{17,9,24}
    first,last:[3]int
    for axis in 0..<3 {first[axis],last[axis]=max(low[axis]-REACH,0),min(high[axis]+REACH,N-1)}
    extent:=last-first+1
    part:=make([]f32,extent.x*extent.y*extent.z);defer delete(part)
    for z in 0..<extent.z {for y in 0..<extent.y {for x in 0..<extent.x {
        p:=first+{x,y,z}
        part[x+extent.x*(y+extent.y*z)]=narrow[p.x+N*(p.y+N*p.z)]
    }}}
    distances_widen(part,extent,low-first,high-first,STEP,NARROW,WIDE,room)
    for z in low.z..=high.z {for y in low.y..=high.y {for x in low.x..=high.x {
        q:=[3]int{x,y,z}-first
        testing.expect_value(t,part[q.x+extent.x*(q.y+extent.y*q.z)],values[x+N*(y+N*z)])
    }}}
}
