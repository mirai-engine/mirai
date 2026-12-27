package ai

import "core:math/linalg"
import "core:testing"
import math "mirai:std/math"

// The time to forget is seconds: at 60 and at 120 Hz it takes as long.
@(test)
a_memory_forgets_what_it_stops_perceiving :: proc(t:^testing.T) {
    for hz in ([]u64{60,120}) {
        dt:=1/f32(hz)
        m:Perception_Memory
        testing.expect_value(t,memory_perceive(&m,7,{1,0,0},.Sight,1,0),Memory_Change.New)
        testing.expect_value(t,memory_perceive(&m,7,{2,0,0},.Hearing,0.5,0),Memory_Change.Again)
        o:=memory_find(&m,7)
        testing.expect(t,o!=nil && o.senses=={.Sight,.Hearing} && o.confidence==1 && o.position=={2,0,0})
        gone:[4]u64
        testing.expect_value(t,memory_forget(&m,0,dt,2,gone[:]),0)
        testing.expect_value(t,memory_forget(&m,hz,dt,2,gone[:]),0)
        o=memory_find(&m,7)
        testing.expect(t,o!=nil && abs(o.confidence-0.5)<1e-4 && o.senses=={})
        // Perceived again, it is sure again; then forgotten after the time to forget.
        memory_perceive(&m,7,{3,0,0},.Sight,1,hz*3/2)
        testing.expect_value(t,memory_forget(&m,hz*7/2-1,dt,2,gone[:]),0)
        testing.expect_value(t,memory_forget(&m,hz*7/2,dt,2,gone[:]),1)
        testing.expect(t,gone[0]==7 && m.count==0 && memory_find(&m,7)==nil)
    }
}

// A report of a past tick leaves the memory as much sooner, and one older
// than what is known of its subject changes nothing.
@(test)
an_older_report_leaves_sooner_and_never_replaces_a_fresher_one :: proc(t:^testing.T) {
    dt:=f32(1.0/60)
    m:Perception_Memory
    gone:[4]u64
    testing.expect_value(t,memory_perceive(&m,1,{1,0,0},.Sight,1,100),Memory_Change.New)
    testing.expect_value(t,memory_perceive(&m,2,{2,0,0},.Hearing,1,100-60),Memory_Change.New)
    testing.expect_value(t,memory_perceive(&m,1,{9,0,0},.Hearing,1,99),Memory_Change.None)
    o:=memory_find(&m,1)
    testing.expect(t,o!=nil && o.position=={1,0,0} && o.senses=={.Sight} && o.last==100)
    testing.expect_value(t,memory_forget(&m,100+60,dt,2,gone[:]),1)
    testing.expect(t,gone[0]==2 && memory_find(&m,1)!=nil)
    testing.expect_value(t,memory_forget(&m,100+120,dt,2,gone[:]),1)
    testing.expect(t,gone[0]==1 && m.count==0)
}

@(test)
a_full_memory_gives_the_least_sure_place_to_a_surer_subject :: proc(t:^testing.T) {
    m:Perception_Memory
    for i in 0..<PERCEPTION_CAPACITY {memory_perceive(&m,u64(i+1),{},.Hearing,0.5+f32(i)*0.01,0)}
    testing.expect_value(t,memory_perceive(&m,100,{},.Hearing,0.2,0),Memory_Change.None)
    testing.expect_value(t,memory_perceive(&m,100,{},.Sight,1,0),Memory_Change.New)
    testing.expect(t,memory_find(&m,1)==nil && memory_find(&m,100)!=nil && m.replaced==1)
    best,ok:=memory_best(&m,{})
    testing.expect(t,ok && best.subject==100)
}

@(test)
sight_takes_points_in_its_cone_and_range :: proc(t:^testing.T) {
    eye,forward:=math.Vec3{0,1.6,0},math.Vec3{0,0,-1}
    testing.expect(t,sight_in_cone(eye,forward,{0,1.6,-5},10,0.5))
    testing.expect(t,!sight_in_cone(eye,forward,{0,1.6,-11},10,0.5))
    testing.expect(t,!sight_in_cone(eye,forward,{5,1.6,-1},10,0.5))
    testing.expect(t,sight_in_cone(eye,forward,{0,1.6,5},10,math.PI))
    // Every half angle, from the definition, with forward of any length and points at the eye.
    rng:=math.rng_make(9)
    axis :: proc(rng:^math.Rng) -> math.Vec3 {return {math.random_range(rng,-1,1),math.random_range(rng,-1,1),math.random_range(rng,-1,1)}}
    for i in 0..<4096 {
        ahead,to:=axis(&rng)*3,axis(&rng)*12
        angle:=math.random_range(&rng,0,3.5)
        if i%64==0 {to={}}
        if i%128==1 {ahead={}}
        want:=linalg.length2(to)<=100
        if angle<math.PI && to!={} {
            _,limit:=math.sincos_det(angle)
            want=want && ahead!={} && linalg.dot(to,ahead)/(linalg.length(ahead)*linalg.length(to))>=limit
        }
        testing.expectf(t,sight_in_cone({},ahead,to,10,angle)==want,"%v from %v within %v",to,ahead,angle)
    }
}

@(test)
places_are_laid_out_and_the_best_kept_in_order :: proc(t:^testing.T) {
    ring:[16]math.Vec3
    n:=places_rings({1,2,3},2,4,2,4,ring[:])
    testing.expect_value(t,n,8)
    for p in ring[:4] {testing.expect(t,abs(linalg.distance(p,math.Vec3{1,2,3})-2)<1e-4 && p.y==2)}
    for p in ring[4:8] {testing.expect(t,abs(linalg.distance(p,math.Vec3{1,2,3})-4)<1e-4)}
    grid:[64]math.Vec3
    testing.expect_value(t,places_grid({},2,1,grid[:]),25)
    // Nearer to a point is better; one input per candidate: its distance.
    inputs:[25]f32
    for p,i in grid[:25] {inputs[i]=linalg.distance(p,math.Vec3{1,0,1})}
    near:=[]Consideration{{input=0,min=0,max=4,response={kind=.Linear,slope=-1,shift_y=1}}}
    best:[3]Place_Score
    kept:=places_best(near,inputs[:],1,best[:])
    testing.expect(t,kept==3 && grid[best[0].index]=={1,0,1} && best[0].score>=best[1].score && best[1].score>=best[2].score)
    testing.expect_value(t,places_best(near,inputs[:],0,best[:]),0)
}
