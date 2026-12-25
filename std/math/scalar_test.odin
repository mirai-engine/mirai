package mirai_math

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:std/base"

@(test)
remap_and_steps_map_ranges :: proc(t:^testing.T) {
    testing.expect_value(t,remap(5,0,10,100,200),f32(150))
    testing.expect_value(t,remap(15,0,10,100,200),f32(250))
    testing.expect_value(t,remap(2,4,0,0,1),f32(0.5))
    testing.expect_value(t,remap(7,3,3,5,9),f32(5))
    testing.expect_value(t,remap_clamped(15,0,10,100,200),f32(200))
    testing.expect_value(t,remap_clamped(-3,0,10,100,200),f32(100))
    testing.expect_value(t,remap_clamped(7,3,3,5,9),f32(5))
    testing.expect_value(t,saturate(1.5),f32(1))
    testing.expect_value(t,saturate(-0.5),f32(0))
    testing.expect_value(t,saturate(0.25),f32(0.25))
    testing.expect_value(t,lerp(f32(2),f32(4),f32(0.25)),f32(2.5))
    testing.expect_value(t,lerp(Vec2{0,10},Vec2{10,0},f32(0.5)),Vec2{5,5})
    testing.expect_value(t,smoothstep(0,1,-1),f32(0))
    testing.expect_value(t,smoothstep(0,1,2),f32(1))
    testing.expect_value(t,smoothstep(2,4,3),f32(0.5))
    testing.expect_value(t,smoothstep(0,1,0.25),f32(0.15625))
    testing.expect_value(t,smoothstep(1,1,0.5),f32(0))
    testing.expect_value(t,smoothstep(1,1,1),f32(1))
    testing.expect_value(t,smootherstep(0,1,0.5),f32(0.5))
    testing.expect(t,smootherstep(0,1,0.25)<smoothstep(0,1,0.25))
    testing.expect_value(t,smootherstep(3,3,4),f32(1))
}

@(test)
approach_never_passes_the_target :: proc(t:^testing.T) {
    testing.expect_value(t,approach(0,10,3),f32(3))
    testing.expect_value(t,approach(9,10,3),f32(10))
    testing.expect_value(t,approach(0,-10,3),f32(-3))
    testing.expect_value(t,approach(5,5,3),f32(5))
    testing.expect(t,test_close3(approach_point(Vec3{0,0,0},Vec3{3,4,0},1),{0.6,0.8,0}))
    testing.expect_value(t,approach_point(Vec3{0,0,0},Vec3{3,4,0},6),Vec3{3,4,0})
    testing.expect_value(t,approach_point(Vec2{1,1},Vec2{1,1},1),Vec2{1,1})
}

@(test)
angles_wrap_and_take_the_short_way :: proc(t:^testing.T) {
    DEG :: f32(RAD_PER_DEG)
    testing.expect(t,test_close(angle_wrap(190*DEG),-170*DEG,1e-5))
    testing.expect(t,test_close(angle_wrap(-190*DEG),170*DEG,1e-5))
    testing.expect(t,test_close(angle_wrap(725*DEG),5*DEG,1e-4))
    testing.expect_value(t,angle_wrap(0),f32(0))
    testing.expect(t,angle_wrap(PI)<0,"The range is closed below and open above")
    for turns in -3..=3 {
        wrapped:=angle_wrap(1+f32(turns)*TAU)
        testing.expect(t,wrapped>=-PI && wrapped<PI && test_close(wrapped,1,1e-4))
    }
    testing.expect(t,test_close(angle_delta(350*DEG,10*DEG),20*DEG,1e-5))
    testing.expect(t,test_close(angle_delta(10*DEG,350*DEG),-20*DEG,1e-5))
    testing.expect(t,test_close(angle_delta(0,90*DEG),90*DEG,1e-5))
    testing.expect(t,test_close(angle_lerp(350*DEG,10*DEG,0.5),360*DEG,1e-4))
    testing.expect(t,test_close(angle_approach(350*DEG,10*DEG,5*DEG),355*DEG,1e-5))
    testing.expect_value(t,angle_approach(350*DEG,10*DEG,30*DEG),10*DEG)
    testing.expect(t,test_close(angle_approach(10*DEG,350*DEG,5*DEG),5*DEG,1e-5))
}

@(test)
damp_does_not_depend_on_the_frame_rate :: proc(t:^testing.T) {
    once:=damp(f32(0),f32(10),4,0.5)
    stepped:=f32(0)
    for _ in 0..<50 {stepped=damp(stepped,f32(10),4,0.01)}
    testing.expect(t,test_close(once,stepped,1e-3))
    testing.expect(t,test_close(once,10*(1-math.exp(f32(-2))),1e-5))
    testing.expect_value(t,damp(f32(3),f32(10),4,0),f32(3))
    testing.expect(t,test_close(damp(f32(0),f32(10),1,1),10*0.6321206,1e-4),"63% of the gap closes in 1/rate seconds")
    vector:=damp(Vec3{0,0,0},Vec3{10,20,30},4,0.5)
    testing.expect(t,test_close3(vector,Vec3{10,20,30}*(once/10),1e-3))
    DEG :: f32(RAD_PER_DEG)
    turned:=damp_angle(350*DEG,10*DEG,4,0.5)
    testing.expect(t,turned>350*DEG && turned<370*DEG,"Angles damp along the short way")
    testing.expect(t,test_close(turned,350*DEG+20*DEG*(once/10),1e-4))
}

@(test)
critical_spring_reaches_the_target_without_overshoot :: proc(t:^testing.T) {
    omega:=spring_omega(0.25)
    value,velocity:=spring_critical(f32(0),f32(0),f32(1),omega,0.25)
    testing.expect(t,test_close(value,0.5,1e-4),"Half of the gap closes in the half life")
    // Any split of the time gives the same state.
    stepped,stepped_velocity:=f32(0),f32(0)
    for _ in 0..<25 {stepped,stepped_velocity=spring_critical(stepped,stepped_velocity,f32(1),omega,0.01)}
    testing.expect(t,test_close(stepped,value,1e-4) && test_close(stepped_velocity,velocity,1e-3))
    position,speed:=f32(0),f32(0)
    highest:=f32(0)
    for _ in 0..<600 {
        position,speed=spring_critical(position,speed,f32(1),omega,1.0/60)
        highest=max(highest,position)
        testing.expect(t,speed>=-1e-5,"From rest it never turns back")
    }
    testing.expect(t,highest<=1.00001 && test_close(position,1,1e-4) && test_close(speed,0,1e-3))
    // A huge step is stable: it lands on the target.
    far,far_speed:=spring_critical(f32(-50),f32(1000),f32(1),omega,100)
    testing.expect(t,test_close(far,1) && test_close(far_speed,0))
    still,still_speed:=spring_critical(f32(3),f32(2),f32(1),omega,0)
    testing.expect_value(t,still,f32(3))
    testing.expect(t,test_close(still_speed,2,1e-5))
    point,point_velocity:=spring_critical(Vec3{0,0,0},Vec3{0,0,0},Vec3{1,2,3},omega,0.25)
    testing.expect(t,test_close3(point,{0.5,1,1.5},1e-4) && test_close3(point_velocity,Vec3{1,2,3}*velocity,1e-3))
    // With velocity toward the target it overshoots, as a real spring would.
    thrown,_:=spring_critical(f32(0.9),f32(20),f32(1),omega,0.05)
    testing.expect(t,thrown>1)
}

@(test)
snap_rounds_to_a_grid :: proc(t:^testing.T) {
    testing.expect_value(t,snap(f32(0.74),0.5),f32(0.5))
    testing.expect_value(t,snap(f32(0.76),0.5),f32(1))
    testing.expect_value(t,snap(f32(-0.76),0.5),f32(-1))
    testing.expect_value(t,snap(f32(0.74),0),f32(0.74))
    testing.expect_value(t,snap(Vec3{0.2,0.3,-1.9},0.5),Vec3{0,0.5,-2})
    testing.expect_value(t,snap(Vec2{0.2,0.3},0),Vec2{0.2,0.3})
    testing.expect_value(t,snap_from(1.3,0.25,1),f32(1.25))
    testing.expect_value(t,snap_from(1.9,0.25,1),f32(2.25))
    DEG :: f32(RAD_PER_DEG)
    testing.expect(t,test_close(snap(52*DEG,15*DEG),45*DEG,1e-5))
}

@(test)
every_ease_starts_at_zero_and_ends_at_one :: proc(t:^testing.T) {
    for kind in Ease {
        testing.expectf(t,test_close(ease_apply(kind,0),0,1e-3),"%v at 0 is %v",kind,ease_apply(kind,0))
        testing.expectf(t,test_close(ease_apply(kind,1),1,1e-3),"%v at 1 is %v",kind,ease_apply(kind,1))
        for step in 0..=100 {
            value:=ease_apply(kind,f32(step)/100)
            if math.is_nan(value) || value<-0.5 || value>1.5 {testing.expectf(t,false,"%v at %d%% is %v",kind,step,value);break}
        }
    }
    testing.expect_value(t,len(Ease),31)
    testing.expect_value(t,Ease.Bounce_In_Out,Ease(30))
    testing.expect_value(t,ease_apply(.Linear,0.3),f32(0.3))
}

@(test)
ease_families_mirror_in_and_out :: proc(t:^testing.T) {
    // The enum lists every family as In, Out, In_Out.
    for family:=int(Ease.Quad_In);family<=int(Ease.Bounce_In);family+=3 {
        ease_in,ease_out,ease_in_out:=Ease(family),Ease(family+1),Ease(family+2)
        for step in 0..=20 {
            x:=f32(step)/20
            mirrored:=1-ease_apply(ease_in,1-x)
            if !test_close(ease_apply(ease_out,x),mirrored,1e-3) {testing.expectf(t,false,"%v at %v is %v, the mirror of In is %v",ease_out,x,ease_apply(ease_out,x),mirrored);break}
            first_half:=ease_apply(ease_in,x)*0.5
            second_half:=0.5+ease_apply(ease_out,x)*0.5
            if !test_close(ease_apply(ease_in_out,x*0.5),first_half,2e-3) || !test_close(ease_apply(ease_in_out,0.5+x*0.5),second_half,2e-3) {
                // Back and elastic use their own constants for the combined curve.
                if family!=int(Ease.Back_In) && family!=int(Ease.Elastic_In) {testing.expectf(t,false,"%v does not join its two halves at %v",ease_in_out,x);break}
            }
        }
        testing.expect(t,test_close(ease_apply(ease_in_out,0.5),0.5,1e-3))
    }
}

@(test)
eases_match_their_reference_values :: proc(t:^testing.T) {
    testing.expect_value(t,ease_quad_in(0.5),f32(0.25))
    testing.expect_value(t,ease_quad_out(0.5),f32(0.75))
    testing.expect_value(t,ease_cubic_in(0.5),f32(0.125))
    testing.expect_value(t,ease_cubic_out(0.5),f32(0.875))
    testing.expect_value(t,ease_quart_in(0.5),f32(0.0625))
    testing.expect_value(t,ease_quint_in(0.5),f32(0.03125))
    testing.expect(t,test_close(ease_sine_in(0.5),1-math.cos(f32(PI/4)),1e-5))
    testing.expect(t,test_close(ease_expo_in(0.5),0.03125,1e-5))
    testing.expect(t,test_close(ease_circ_in(0.6),0.2,1e-5))
    testing.expect(t,test_close(ease_bounce_out(0.5),0.765625,1e-5))
    testing.expect(t,test_close(ease_bounce_out(0.2),0.3025,1e-5))
    // Penner's back with the classic overshoot of 1.70158.
    testing.expect(t,test_close(ease_back_in(0.5),-0.0876975,1e-5))
    testing.expect(t,test_close(ease_back_out(0.5),1.0876975,1e-5))
    lowest:=f32(0)
    for step in 0..=100 {lowest=min(lowest,ease_back_in(f32(step)/100))}
    testing.expect(t,test_close(lowest,-0.1,2e-3),"Back pulls back about a tenth before going")
    testing.expect(t,test_close(ease_back_in_out(0.25),-0.0996818,1e-4))
    // Penner's elastic with a period of 0.3.
    testing.expect(t,test_close(ease_elastic_out(0.5),1.015625,1e-4))
    testing.expect(t,test_close(ease_elastic_in(0.5),-0.015625,1e-4))
    testing.expect(t,test_close(ease_elastic_out(0.15),1.3535534,1e-3),"The first swing goes well past the target")
    for kind in ([?]Ease{.Quad_In,.Cubic_Out,.Sine_In_Out,.Expo_In,.Circ_Out,.Quint_In_Out}) {
        previous:=f32(0)
        for step in 1..=100 {
            value:=ease_apply(kind,f32(step)/100)
            if value<previous-1e-6 {testing.expectf(t,false,"%v goes back at %d%%",kind,step);break}
            previous=value
        }
    }
}

@(test)
curves_pass_through_their_points :: proc(t:^testing.T) {
    a,b,c,d:=Vec3{0,0,0},Vec3{1,2,0},Vec3{3,2,1},Vec3{4,0,1}
    testing.expect_value(t,bezier_quadratic(a,b,c,0),a)
    testing.expect_value(t,bezier_quadratic(a,b,c,1),c)
    testing.expect(t,test_close3(bezier_quadratic(a,b,c,0.5),a*0.25+b*0.5+c*0.25))
    testing.expect_value(t,bezier_cubic(a,b,c,d,0),a)
    testing.expect_value(t,bezier_cubic(a,b,c,d,1),d)
    testing.expect(t,test_close3(bezier_cubic(a,b,c,d,0.5),(a+b*3+c*3+d)/8))
    testing.expect(t,test_close3(bezier_cubic_tangent(a,b,c,d,0),(b-a)*3) && test_close3(bezier_cubic_tangent(a,b,c,d,1),(d-c)*3))
    testing.expect(t,test_close3(bezier_quadratic_tangent(a,b,c,0),(b-a)*2) && test_close3(bezier_quadratic_tangent(a,b,c,1),(c-b)*2))
    testing.expect_value(t,bezier_cubic(f32(0),f32(0),f32(1),f32(1),0.5),f32(0.5))
    // Tangents agree with finite differences.
    for x in ([3]f32{0.2,0.5,0.9}) {
        STEP :: 1e-3
        numeric:=(bezier_cubic(a,b,c,d,x+STEP)-bezier_cubic(a,b,c,d,x-STEP))/(2*STEP)
        testing.expect(t,test_close3(bezier_cubic_tangent(a,b,c,d,x),numeric,1e-2))
        numeric=(catmull_rom(a,b,c,d,x+STEP)-catmull_rom(a,b,c,d,x-STEP))/(2*STEP)
        testing.expect(t,test_close3(catmull_rom_tangent(a,b,c,d,x),numeric,1e-2))
    }
    testing.expect_value(t,hermite(a,b,c,d,0),a)
    testing.expect(t,test_close3(hermite(a,b,c,d,1),c))
    testing.expect(t,test_close3((hermite(a,b,c,d,1e-3)-a)/1e-3,b,2e-2),"It leaves with the first derivative")
    testing.expect(t,test_close3((c-hermite(a,b,c,d,1-1e-3))/1e-3,d,2e-2),"It arrives with the second")
    testing.expect_value(t,catmull_rom(a,b,c,d,0),b)
    testing.expect(t,test_close3(catmull_rom(a,b,c,d,1),c))
    testing.expect(t,test_close3(catmull_rom_tangent(a,b,c,d,0),(c-a)*0.5) && test_close3(catmull_rom_tangent(a,b,c,d,1),(d-b)*0.5))
    // Four points on a line, evenly spaced: every spline stays on it at even speed.
    p0,p1,p2,p3:=Vec2{0,0},Vec2{1,1},Vec2{2,2},Vec2{3,3}
    testing.expect(t,linalg.length(catmull_rom(p0,p1,p2,p3,0.25)-Vec2{1.25,1.25})<1e-5)
    testing.expect(t,linalg.length(b_spline(p0,p1,p2,p3,0.25)-Vec2{1.25,1.25})<1e-5)
    testing.expect(t,test_close3(b_spline(a,b,c,d,0),(a+b*4+c)/6),"A B-spline starts near its second point, not on it")
    testing.expect(t,test_close3(b_spline(a,b,c,d,1),(b+c*4+d)/6))
    // Consecutive B-spline segments join.
    e:=Vec3{5,1,0}
    testing.expect(t,test_close3(b_spline(a,b,c,d,1),b_spline(b,c,d,e,0)))
}

// A path sampled by length goes through its points, its samples about a piece
// apart, never rises between two points that do not rise, stays in its box,
// and fits what holds them, whatever the points are.
@(test)
a_sampled_path_goes_through_its_points_and_fits :: proc(t:^testing.T) {
    points:=[]Path_Point{
        {position={0,0,0},width=2,height=1,speed=1},{position={0,0,-10},width=4,height=1,speed=3},{position={10,-1,-10},width=4,height=3,speed=1},
    }
    out:[64]Path_Point
    count:=path_sample(points,1,out[:])
    testing.expect(t,count>=21 && count<=23,"about a piece apart")
    testing.expect(t,out[0]==points[0] && out[count-1]==points[2])
    through:=false
    for p in out[:count] {through||=p==points[1]}
    testing.expect(t,through,"through every point")
    box:=path_box(points)
    for i in 1..<count {
        gap:=linalg.length(out[i].position-out[i-1].position)
        testing.expectf(t,gap>0.5 && gap<1.3,"a gap of %v",gap)
        testing.expectf(t,out[i].position.y<=out[i-1].position.y,"it falls at %d: %v after %v",i,out[i].position.y,out[i-1].position.y)
        testing.expectf(t,aabb_contains_point(aabb_expand(box,1e-4),out[i].position),"%v in its box %v",out[i].position,box)
    }
    testing.expect(t,abs(out[5].width-3)<1e-5 && out[5].height==1 && abs(out[5].speed-2)<1e-5,"width, height and speed in proportion")
    // Too few samples for a piece: they spread out, and the ends stay.
    short:[8]Path_Point
    count=path_sample(points,1,short[:])
    testing.expect(t,count>=3 && count<=8 && short[count-1]==points[2])
    nan:=math.nan_f32()
    for c in ([]struct{points:[]Path_Point,piece:f32,room:int}{
        {points[:1],1,64},{points,0,64},{points,nan,64},{points,1,3},
        {{{position={nan,0,0}},{position={0,0,1}}},1,64},{{{},{position={1e38,0,0}}},1,64},{{{},{}},1,64},
    }) {
        written:=path_sample(c.points,c.piece,out[:c.room])
        testing.expect(t,written==0 || written>=len(c.points) && written<=c.room)
    }
    for segment in ([]int{-1,2,max(int)}) {
        p,_:=path_at(points,segment,0.5)
        testing.expect_value(t,p,Path_Point{})
    }
}

// The most two paths of one curve part, m: a segment of points and what
// path_split made of it at t, or any other segment, which only moves by one.
@(private="file")
test_split_apart :: proc(points,cut:[]Path_Point,segment:int,t:f32) -> (apart:f32) {
    for i in 0..<len(points)-1 {
        for k in 0..=32 {
            u:=f32(k)/32
            before,_:=path_at(points,i,u)
            at,along:=i>segment?i+1:i,u
            if i==segment {at,along=u<t?i:i+1,u<t?u/t:(u-t)/(1-t)}
            after,_:=path_at(cut,at,along)
            apart=max(apart,linalg.length(after.position-before.position),abs(after.width-before.width),abs(after.roll-before.roll))
        }
    }
    return
}

// With automatic tangents a path is the Catmull-Rom curve seen from above, and
// one given on a side of a point changes the segment of that side alone. An arc
// between two straights joins them in one direction, each with a tangent as
// long as its own segment takes: the straights stay straight and the arc round.
// A sampled path takes the length it has.
@(test)
a_path_follows_the_tangents_it_is_given :: proc(t:^testing.T) {
    automatic:=[]Path_Point{{position={0,0,0},width=2},{position={6,1,-4},width=1,roll=1},{position={0,1,-8},width=1},{position={6,3,-12},width=4}}
    sided:=[4]Path_Point{}
    copy(sided[:],automatic)
    _,_,_,arrive:=path_segment(automatic,0)
    sided[1].tangent,sided[1].arrive,sided[1].leave=.Broken,arrive,{0,9,0}
    for k in 0..=32 {
        u:=f32(k)/32
        for i in 0..<3 {
            p0:=i>0?automatic[i-1].position:2*automatic[0].position-automatic[1].position
            p3:=i<2?automatic[i+2].position:2*automatic[3].position-automatic[2].position
            p,tangent:=path_at(automatic,i,u)
            curve,along:=catmull_rom(p0,automatic[i].position,automatic[i+1].position,p3,u),catmull_rom_tangent(p0,automatic[i].position,automatic[i+1].position,p3,u)
            testing.expectf(t,linalg.length(p.position.xz-curve.xz)<1e-5 && linalg.length(tangent.xz-along.xz)<1e-4,"segment %d at %v: %v, not %v",i,u,p.position,curve)
            given,_:=path_at(sided[:],i,u)
            testing.expectf(t,(given.position==p.position)==(i!=1 || k==0 || k==32),"a tangent out of point 1 at %v of segment %d",u,i)
        }
    }
    _,out:=path_at(sided[:],1,0)
    testing.expect_value(t,out,Vec3{0,9,0})

    RADIUS :: f32(5)
    round:=arc_tangent(0.5*math.PI,RADIUS)
    belt:=[]Path_Point{
        {position={0,2,10}},
        {position={0,2,0},tangent=.Aligned,arrive={0,0,-10},leave={0,0,-round}},
        {position={RADIUS,2,-RADIUS},tangent=.Aligned,arrive={round,0,0},leave={20,0,0}},
        {position={RADIUS+20,2,-RADIUS}},
    }
    for k in 0..=64 {
        u:=f32(k)/64
        first,_:=path_at(belt,0,u)
        arc,_:=path_at(belt,1,u)
        last,_:=path_at(belt,2,u)
        testing.expectf(t,first.position.x==0 && last.position.z==-RADIUS && arc.position.y==2,"the straights stay straight and all of it level at %v",u)
        testing.expectf(t,abs(linalg.length(arc.position-Vec3{RADIUS,2,0})-RADIUS)<3e-4*RADIUS,"the arc is round at %v: %v",u,arc.position)
    }
    for i in 1..=2 {
        _,into:=path_at(belt,i-1,1)
        _,from:=path_at(belt,i,0)
        testing.expectf(t,linalg.dot(linalg.normalize(into),linalg.normalize(from))>0.99999 && abs(linalg.length(into)-linalg.length(from))>1,"point %d: from %v to %v",i,into,from)
    }
    for c in ([]struct{degrees,off:f32}{{15,1e-6},{45,1e-5},{90,3e-4}}) {
        angle:=c.degrees*RAD_PER_DEG
        long:=arc_tangent(angle,RADIUS)
        far:f32
        for k in 0..=32 {
            p:=hermite(Vec2{RADIUS,0},Vec2{0,long},Vec2{math.cos(angle),math.sin(angle)}*RADIUS,Vec2{-math.sin(angle),math.cos(angle)}*long,f32(k)/32)
            far=max(far,abs(linalg.length(p)-RADIUS)/RADIUS)
        }
        testing.expectf(t,far<c.off,"an arc of %v degrees is %v of its radius off",c.degrees,far)
    }

    hump:=[]Path_Point{{tangent=.Broken,leave={0,60,0},width=1},{position={4,0,0},tangent=.Broken,arrive={0,-60,0},width=1}}
    samples:[128]Path_Point
    count:=path_sample(hump,1,samples[:])
    testing.expect(t,count>20 && samples[0].leave=={} && samples[count-1].arrive=={},"a hump of 30 m takes samples for its length, without tangents")
    for i in 1..<count {testing.expectf(t,samples[i].tangent==.Auto && linalg.length(samples[i].position-samples[i-1].position)<3,"a gap at %d",i)}
}

// A tangent given of no length is a cusp, not an automatic one: the curve stops
// at its point, and still goes a way there, out of it or into it.
@(test)
a_tangent_of_no_length_is_a_cusp :: proc(t:^testing.T) {
    corner:=[]Path_Point{{},{position={4,0,0}},{position={4,3,9}}}
    for mode in Path_Tangent {
        corner[1].tangent=mode
        _,_,_,into:=path_segment(corner,0)
        _,out,_,_:=path_segment(corner,1)
        testing.expectf(t,(into=={})==(mode!=.Auto) && (out=={})==(mode!=.Auto),"%v: %v and %v",mode,into,out)
        before,after:=path_direction(corner,0,1),path_direction(corner,1,0)
        testing.expectf(t,abs(linalg.length(before)-1)<1e-5 && abs(linalg.length(after)-1)<1e-5,"%v: it goes %v and then %v",mode,before,after)
    }
    bowed:=[]Path_Point{{tangent=.Broken},{position={4,0,0},tangent=.Broken,arrive={0,-6,0}}}
    still:=[]Path_Point{{tangent=.Broken},{tangent=.Broken}}
    both:=[]Path_Point{{tangent=.Broken},{position={0,0,-2},tangent=.Broken}}
    for c in ([]struct{name:string,points:[]Path_Point,segment:int,t:f32,way:Vec3}{
        {"out of a cusp, toward the tangent at the other end",bowed,0,0,linalg.normalize(Vec3{12,6,0})},
        {"where the curve goes on",bowed,0,1,{0,-1,0}},
        {"out of a cusp into another",both,0,0,{0,0,-1}},{"into it",both,0,1,{0,0,-1}},
        {"no length",still,0,0.5,{}},{"no segment",both,1,0,{}},{"none before",both,-1,1,{}},
    }) {
        way:=path_direction(c.points,c.segment,c.t)
        testing.expectf(t,linalg.length(way-c.way)<1e-5,"%s: %v",c.name,way)
    }
}

// The box of a segment holds its curve and is no larger, whatever way its
// tangents carry it: the Bezier polygon of the arch here is a third higher, and
// that of the S more than three times as wide.
@(test)
the_box_of_a_path_segment_is_that_of_its_curve :: proc(t:^testing.T) {
    S :: f32(0.8660254) // 9 * t * (1 - t) * (2 t - 1) at its highest
    for c in ([]struct{name:string,points:[]Path_Point,low,high:f32}{ // of y
        {"level",{{position={0,1,0}},{position={4,1,0}}},1,1},
        {"an arch",{{tangent=.Broken,leave={0,12,0}},{position={4,0,0},tangent=.Broken,arrive={0,-12,0}}},0,3},
        {"an S",{{tangent=.Broken,leave={0,-9,6}},{position={4,0,0},tangent=.Broken,arrive={0,-9,-6}}},-S,S},
        {"an S with every axis turning",{{position={1,0,2},tangent=.Aligned,leave={-30,-9,45}},{position={-3,0,5},tangent=.Aligned,arrive={-24,-9,60}}},-S,S},
        {"straight up",{{tangent=.Broken,leave={0,8,0}},{position={0,8,0},tangent=.Broken,arrive={0,8,0}}},0,8},
        {"past one end",{{tangent=.Broken},{position={0,8,0},tangent=.Broken,arrive={0,-27,0}}},0,10.62845},
        {"between cusps",{{tangent=.Broken},{position={2,8,-3},tangent=.Broken}},0,8},
        {"automatic",{{position={0,3,0}},{position={6,1,-4}},{position={0,1,-8}}},1,3},
        {"as large as the squares of f32 are not",{{tangent=.Broken,leave={0,4e30,0}},{position={4,0,0},tangent=.Broken,arrive={0,-4e30,0}}},0,1e30},
    }) {
        box:=path_segment_box(c.points,0)
        near:=1e-4*max(1,abs(c.high))
        testing.expectf(t,abs(box.min.y-c.low)<near && abs(box.max.y-c.high)<near,"%s: %v",c.name,box)
        seen:=Aabb{max(f32),-max(f32)}
        for k in 0..=1024 {
            p,_:=path_at(c.points,0,f32(k)/1024)
            testing.expectf(t,aabb_contains_point(aabb_expand(box,1e-2*near),p.position),"%s: %v out of %v",c.name,p.position,box)
            seen=aabb_merge(seen,{p.position,p.position})
        }
        for axis in 0..<3 {testing.expectf(t,seen.min[axis]-box.min[axis]<near && box.max[axis]-seen.max[axis]<near,"%s: %v around %v",c.name,box,seen)}
    }
}

// The nearest place of a cubic is as near as the nearest of its samples, also
// where its tangents fold it far out of the straight between its ends.
@(test)
the_nearest_place_of_a_cubic_is_no_farther_than_any_sample :: proc(t:^testing.T) {
    SAMPLES :: 2048
    for c in ([]struct{name:string,a,m0,b,m1:Vec3}{
        {"straight",{0,0,0},{0,0,-12},{0,0,-12},{0,0,-12}},
        {"a bend",{0,0,0},{0,0,-8},{5,1,-5},{8,0,0}},
        {"between cusps",{0,0,0},{},{4,0,3},{}},
        {"a loop",{0,0,0},{90,0,0},{1,0,0.5},{0,20,-90}},
        {"folded three times",{0,0,0},{120,0,0},{1,2,0},{120,0,0}},
        {"from a point back to it",{0,0,0},{60,0,30},{0,0,0},{-20,40,0}},
        {"no length",{1,2,3},{},{1,2,3},{}},
    }) {
        rng:=base.rng_make(7)
        for _ in 0..<64 {
            // Beside the curve, where the wrong fold is about as near.
            p:=hermite(c.a,c.m0,c.b,c.m1,random_f32(&rng))+random_in_sphere(&rng)*0.3
            nearest:=max(f32)
            for k in 0..=SAMPLES {nearest=min(nearest,linalg.length(hermite(c.a,c.m0,c.b,c.m1,f32(k)/SAMPLES)-p))}
            at,far:=hermite_nearest(c.a,c.m0,c.b,c.m1,p)
            testing.expectf(t,at>=0 && at<=1 && abs(linalg.length(hermite(c.a,c.m0,c.b,c.m1,at)-p)-math.sqrt(far))<1e-3,"%s: %v m away at %v",c.name,math.sqrt(far),at)
            testing.expectf(t,math.sqrt(far)<nearest+1e-3,"%s: %v m from %v, and a sample is %v",c.name,math.sqrt(far),p,nearest)
        }
    }
    nan:=math.nan_f32()
    for p in ([]Vec3{{nan,0,0},{max(f32),max(f32),0}}) {
        _,far:=hermite_nearest(Vec3{},Vec3{0,0,-1},Vec3{0,0,-1},Vec3{0,0,-1},p)
        testing.expectf(t,!(far<max(f32)),"%v is nowhere near: %v",p,far)
    }
}

// The tangent of an arc is finite whatever it is asked for: zero for a whole
// turn or more, or for what is not a number or has no finite length.
@(test)
the_tangent_of_an_arc_is_always_finite :: proc(t:^testing.T) {
    nan,inf:=math.nan_f32(),math.inf_f32(1)
    for c in ([]struct{angle,radius:f32,zero:bool}{
        {math.PI,5,false},{-math.PI,5,false},{6.28,5,false},{6.283185,1,false},
        {math.TAU,5,true},{-math.TAU,5,true},{7,5,true},{1e30,5,true},{0,5,true},{1,0,true},
        {nan,5,true},{inf,5,true},{-inf,5,true},{1,nan,true},{1,inf,true},{1,-inf,true},{0,inf,true},{6.28,max(f32),true},
    }) {
        long:=arc_tangent(c.angle,c.radius)
        testing.expectf(t,abs(long)<=max(f32) && (long==0)==c.zero && (c.zero || (long>0)==(c.angle>0)),"%v: %v",c,long)
    }
}

// A path cut anywhere stays where it was, its automatic tangents too, also
// when the points are cut in their own room and where a tangent has no length.
@(test)
a_path_split_keeps_its_curve :: proc(t:^testing.T) {
    room:[8]Path_Point
    for c in ([]struct{name:string,points:[]Path_Point}{
        {"two points",{{position={0,0,0},width=1},{position={0,0,-12},width=3,roll=1}}},
        {"automatic",{{position={0,0,0},width=2},{position={6,1,-4},width=1,roll=1},{position={0,1,-8},width=1},{position={6,3,-12},width=4},{position={9,-4,-12},width=1}}},
        {"given",{{tangent=.Broken,leave={0,12,0}},{position={4,0,0},tangent=.Broken,arrive={0,-12,0},leave={5,0,0}},{position={9,2,3},tangent=.Broken,arrive={0,0,7}}}},
        {"a cusp between automatic ones",{{position={0,0,0}},{position={0,0,-5},tangent=.Aligned},{position={5,2,-5}}}},
        {"there and back",{{position={0,0,0}},{position={0,0,-5}},{position={0,0,0}}}},
    }) {
        for segment in 0..<len(c.points)-1 {
            for at in ([]f32{0.1,0.5,0.875}) {
                count:=path_split(c.points,segment,at,room[:])
                testing.expect_value(t,count,len(c.points)+1)
                apart:=test_split_apart(c.points,room[:count],segment,at)
                testing.expectf(t,apart<2e-5,"%s: segment %d cut at %v moves %v m",c.name,segment,at,apart)
                own:[8]Path_Point
                copy(own[:],c.points)
                testing.expect_value(t,path_split(own[:len(c.points)],segment,at,own[:]),count)
                testing.expectf(t,own==room,"%s: in its own room",c.name)
                // What was given stays as it was given, a cusp a cusp; the new point and one that was automatic are in line.
                for p,i in room[:count] {
                    was:=i==segment+1?Path_Point{}:c.points[i>segment?i-1:i]
                    beside:=i>=segment && i<=segment+2
                    testing.expectf(t,p.tangent==(was.tangent==.Auto && beside?.Aligned:was.tangent),"%s: point %d of segment %d is %v",c.name,i,segment,p.tangent)
                    if was.tangent!=.Auto {testing.expectf(t,(p.arrive=={})==(was.arrive=={}) && (p.leave=={})==(was.leave=={}),"%s: point %d from %v to %v",c.name,i,was,p)}
                }
                room={}
            }
        }
    }
    two:=[]Path_Point{{width=1},{position={0,0,-1},width=1}}
    for c in ([]struct{segment:int,t:f32,room:int}{{-1,0.5,8},{1,0.5,8},{max(int),0.5,8},{0,0,8},{0,1,8},{0,math.nan_f32(),8},{0,0.5,2}}) {
        testing.expectf(t,path_split(two,c.segment,c.t,room[:c.room])==0 && room[0]=={},"%v",c)
    }
}

@(test)
arc_table_gives_constant_speed :: proc(t:^testing.T) {
    SAMPLES :: 65
    // A quarter of a circle of radius 2, sampled unevenly along its length by a squared parameter.
    points:[SAMPLES]Vec2
    lengths:[SAMPLES]f32
    for &point,i in points {
        s:=f32(i)/(SAMPLES-1)
        angle:=s*s*(PI/2)
        point={2*math.cos(angle),2*math.sin(angle)}
    }
    total:=arc_table_build(points[:],lengths[:])
    testing.expect(t,test_close(total,PI,2e-3))
    testing.expect_value(t,lengths[0],f32(0))
    testing.expect_value(t,lengths[SAMPLES-1],total)
    testing.expect_value(t,arc_table_parameter(lengths[:],0),f32(0))
    testing.expect_value(t,arc_table_parameter(lengths[:],-1),f32(0))
    testing.expect_value(t,arc_table_parameter(lengths[:],total+1),f32(1))
    // Half of the length is half of the angle, which the squared parameter reaches at sqrt(0.5).
    halfway:=arc_table_parameter(lengths[:],total*0.5)
    testing.expect(t,test_close(halfway,math.sqrt(f32(0.5)),2e-3))
    for step in 0..=10 {
        distance:=total*f32(step)/10
        parameter:=arc_table_parameter(lengths[:],distance)
        testing.expect(t,test_close(arc_table_distance(lengths[:],parameter),distance,1e-3))
    }
    testing.expect_value(t,arc_table_distance(lengths[:],0),f32(0))
    testing.expect_value(t,arc_table_distance(lengths[:],2),total)
    testing.expect_value(t,arc_table_parameter(nil,1),f32(0))
    testing.expect_value(t,arc_table_distance(lengths[:1],0.5),f32(0))
    flat:=[3]Vec3{{1,1,1},{1,1,1},{1,1,1}}
    testing.expect_value(t,arc_table_build(flat[:],lengths[:3]),f32(0))
    testing.expect_value(t,arc_table_parameter(lengths[:3],0.5),f32(1))
}

