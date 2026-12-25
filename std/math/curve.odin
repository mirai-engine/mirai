package mirai_math

import "core:math"
import "core:math/linalg"

// Parametric curves over floats or vectors, with t from 0 to 1 along one segment.

bezier_quadratic :: proc "contextless" (p0,p1,p2:$T,t:f32) -> T {
    u:=1-t
    return p0*(u*u)+p1*(2*u*t)+p2*(t*t)
}
// The derivative with respect to t: the direction of travel, not unit.
bezier_quadratic_tangent :: proc "contextless" (p0,p1,p2:$T,t:f32) -> T {
    return (p1-p0)*(2*(1-t))+(p2-p1)*(2*t)
}
bezier_cubic :: proc "contextless" (p0,p1,p2,p3:$T,t:f32) -> T {
    u:=1-t
    return p0*(u*u*u)+p1*(3*u*u*t)+p2*(3*u*t*t)+p3*(t*t*t)
}
bezier_cubic_tangent :: proc "contextless" (p0,p1,p2,p3:$T,t:f32) -> T {
    u:=1-t
    return (p1-p0)*(3*u*u)+(p2-p1)*(6*u*t)+(p3-p2)*(3*t*t)
}
// From p0 to p1, leaving with derivative m0 and arriving with m1.
hermite :: proc "contextless" (p0,m0,p1,m1:$T,t:f32) -> T {
    t2:=t*t
    t3:=t2*t
    return p0*(2*t3-3*t2+1)+m0*(t3-2*t2+t)+p1*(-2*t3+3*t2)+m1*(t3-t2)
}
// The segment from p1 to p2 of the curve through the four points.
catmull_rom :: proc "contextless" (p0,p1,p2,p3:$T,t:f32) -> T {
    t2:=t*t
    t3:=t2*t
    return (p1*2+(p2-p0)*t+(p0*2-p1*5+p2*4-p3)*t2+(p1*3-p0-p2*3+p3)*t3)*0.5
}
catmull_rom_tangent :: proc "contextless" (p0,p1,p2,p3:$T,t:f32) -> T {
    return ((p2-p0)+(p0*2-p1*5+p2*4-p3)*(2*t)+(p1*3-p0-p2*3+p3)*(3*t*t))*0.5
}
// A segment of the uniform cubic B-spline of the four control points: it
// passes near them, not through them, and joins its neighbors smoothly.
b_spline :: proc "contextless" (p0,p1,p2,p3:$T,t:f32) -> T {
    t2:=t*t
    t3:=t2*t
    u:=1-t
    return (p0*(u*u*u)+p1*(3*t3-6*t2+4)+p2*(-3*t3+3*t2+3*t+1)+p3*t3)*(1.0/6)
}

// The length of the tangents at both ends of a Hermite segment that follows an
// arc of a circle, turning angle rad at radius: a quarter turn stays within
// 0.03 % of the radius from the circle, and a tighter one closer. Zero for an
// arc of a whole turn or more, or one whose length is not finite. The same on
// every platform.
arc_tangent :: proc "contextless" (angle,radius:f32) -> f32 {
    if !(abs(angle)<math.TAU) {return 0}
    sin,cos:=sincos_det(0.25*angle)
    long:=4*sin/cos*radius // 4 * tan(angle / 4) * radius
    return abs(long)<=max(f32)?long:0
}

// Where the cubic Hermite from a to b, with derivatives m0 and m1 there, passes
// nearest p, seen from above when all are of two axes: its t and the square of
// the distance there, not finite when p is not. Chords find the stretch, more of
// them the farther the tangents carry the curve from the straight, up to
// NEAREST_CHORDS_MOST, and Newton the place in it.
hermite_nearest :: proc "contextless" (a,m0,b,m1,p:[$N]f32) -> (t,far:f32) {
    // The curve as c0 + c1 t + c2 t^2 + c3 t^3, from p.
    c0,c1,c2,c3:=a-p,m0,3*(b-a)-2*m0-m1,2*(a-b)+m0+m1
    at :: #force_inline proc "contextless" (c0,c1,c2,c3:[N]f32,t:f32) -> [N]f32 {return c0+t*(c1+t*(c2+t*c3))}
    // A chord is as far from its curve as the second derivative, the most at an end, over the square of how
    // many there are: about a hundredth of the straight for the bends of automatic tangents.
    chords:=NEAREST_CHORDS
    bend:=math.sqrt(math.sqrt(max(linalg.length2(c2),linalg.length2(c2+3*c3))/(9*linalg.length2(b-a))))
    if bend>1 {chords=int(min(math.ceil(NEAREST_CHORDS*bend),NEAREST_CHORDS_MOST))}
    far=max(f32)
    from:=c0
    for k in 1..=chords {
        to:=at(c0,c1,c2,c3,f32(k)/f32(chords))
        chord:=to-from
        long:=linalg.length2(chord)
        s:=long>0?clamp(-linalg.dot(from,chord)/long,0,1):0
        if d:=linalg.length2(from+chord*s);d<far {far,t=d,(f32(k-1)+s)/f32(chords)}
        from=to
    }
    // Newton on the derivative of the square distance, which is zero at the nearest place, or half of the stretch
    // that holds it where Newton leaves it, as beside a cusp.
    found:=t
    low,high:=max(t-1/f32(chords),0),min(t+1/f32(chords),1)
    for _ in 0..<NEAREST_STEPS {
        c:=at(c0,c1,c2,c3,t)
        d1:=c1+t*(2*c2+t*3*c3)
        slope:=linalg.dot(c,d1)
        curve:=linalg.length2(d1)+linalg.dot(c,2*c2+t*6*c3)
        if slope>0 {high=t} else {low=t}
        next:=curve>0?clamp(t-slope/curve,0,1):-1
        if !(next>=low && next<=high) {next=0.5*(low+high)}
        if abs(next-t)<1e-6 {break}
        t=next
    }
    first:=linalg.length2(at(c0,c1,c2,c3,found))
    far=linalg.length2(at(c0,c1,c2,c3,t))
    if first<far {t,far=found,first}
    return
}
@(private) NEAREST_CHORDS :: 8
@(private) NEAREST_CHORDS_MOST :: 64
@(private) NEAREST_STEPS :: 8 // two or three are enough away from a cusp

// How the curve of a path passes one of its points. Four bytes, as every field
// of a Path_Point: its bytes are hashed as they lie and none is padding.
Path_Tangent :: enum u32 {
    Auto,    // with the tangents of path_segment, whatever arrive and leave hold
    Aligned, // with arrive and leave, which who edits one keeps in one line: smooth, with a length on each side
    Broken,  // with arrive and leave, each on its own: it may turn sharply
}

// A point of a path, with what lies along it there: its width and height, the
// speed of what goes along it (water, a walker) and how it leans; and the
// tangents the curve comes in and goes out with, apart, so an arc meets a
// straight in one direction with a length for each. One given of no length is
// a cusp: the curve stops there and may turn any way.
Path_Point :: struct {
    position:Vec3,
    width,height:f32,
    speed:f32, // m/s toward the last point
    roll:f32,  // rad, around the path, of a mesh laid along it
    tangent:Path_Tangent, // whether the curve takes arrive and leave
    arrive,leave:Vec3,    // m, unless Auto: the derivative by t of the segment that ends here and of the one that starts here
}

// The segment of a path from points[segment] to the next as a cubic Hermite:
// its ends and the derivative by t at each, the tangents given or else the
// automatic ones. Those are in x and z those of the Catmull-Rom curve through
// the points, whose ends go on straight, and in y the slopes of the monotone
// cubic of Fritsch and Carlson, so a path that never rises from point to point
// never rises between them. Zero for a segment the points do not have.
path_segment :: proc "contextless" (points:[]Path_Point,segment:int) -> (a,m0,b,m1:Vec3) #no_bounds_check {
    if segment<0 || segment>=len(points)-1 {return}
    // The slope of y at a point between two rises, zero where it turns or
    // stops, and at most three times the lesser rise, which keeps it monotone.
    automatic :: proc "contextless" (before,at,after:Vec3) -> Vec3 {
        d0,d1:=at.y-before.y,after.y-at.y
        rise:=d0*d1>0?clamp(0.5*(d0+d1),-3*min(abs(d0),abs(d1)),3*min(abs(d0),abs(d1))):0
        return {0.5*(after.x-before.x),rise,0.5*(after.z-before.z)}
    }
    a,m0=points[segment].position,points[segment].leave
    b,m1=points[segment+1].position,points[segment+1].arrive
    if points[segment].tangent==.Auto {m0=automatic(segment>0?points[segment-1].position:2*a-b,a,b)}
    if points[segment+1].tangent==.Auto {m1=automatic(a,b,segment+2<len(points)?points[segment+2].position:2*b-a)}
    return
}

// The point of a path at t, from 0 to 1, of its segment from points[segment]
// to the next (path_segment), and the derivative of its position by t; the
// rest goes in proportion, and the tangents of the point stay zero. Zero for a
// segment the points do not have.
path_at :: proc "contextless" (points:[]Path_Point,segment:int,t:f32) -> (p:Path_Point,tangent:Vec3) #no_bounds_check {
    if segment<0 || segment>=len(points)-1 {return}
    a,b:=points[segment],points[segment+1]
    from,m0,to,m1:=path_segment(points,segment)
    // From the rise, so a level segment stays exactly level.
    p={
        position=from+(to-from)*(3*t*t-2*t*t*t)+m0*(t*t*t-2*t*t+t)+m1*(t*t*t-t*t),
        width=a.width+(b.width-a.width)*t,height=a.height+(b.height-a.height)*t,
        speed=a.speed+(b.speed-a.speed)*t,roll=a.roll+(b.roll-a.roll)*t,
    }
    tangent=(from-to)*(6*t*t-6*t)+m0*(3*t*t-4*t+1)+m1*(3*t*t-2*t)
    return
}

// The way a path goes at t, from 0 to 1, of a segment, unit: that of its
// derivative (path_at) and, at a cusp, where that is zero, the way the curve
// comes out of it or goes into it. Zero for a segment of no length or one the
// points do not have.
path_direction :: proc "contextless" (points:[]Path_Point,segment:int,t:f32) -> Vec3 {
    _,tangent:=path_at(points,segment,t)
    if way:=linalg.normalize0(tangent);way!={} {return way}
    a,m0,b,m1:=path_segment(points,segment)
    if way:=linalg.normalize0(3*(b-a)-(t<0.5?m1:m0));way!={} {return way}
    return linalg.normalize0(b-a)
}

// Puts one more point in a path, at t of a segment, and leaves its curve where
// it was: De Casteljau cuts the segment, and the points at both ends of it are
// given the tangents that were automatic, which the new point would change. The
// new one and those are Aligned.
// out may be points with room after them. Returns how many points it wrote:
// zero for a segment the points do not have, a t not between 0 and 1 or an out
// without room for one more.
path_split :: proc "contextless" (points:[]Path_Point,segment:int,t:f32,out:[]Path_Point) -> int #no_bounds_check {
    n:=len(points)
    if segment<0 || segment>=n-1 || !(t>0 && t<1) || len(out)<=n {return 0}
    a,b:=points[segment],points[segment+1]
    _,m0,_,m1:=path_segment(points,segment)
    middle,tangent:=path_at(points,segment,t)
    // An automatic tangent is the same on both sides of its point.
    if a.tangent==.Auto {a.tangent,a.arrive=.Aligned,m0}
    if b.tangent==.Auto {b.tangent,b.leave=.Aligned,m1}
    a.leave,b.arrive=m0*t,m1*(1-t)
    middle.tangent,middle.arrive,middle.leave=.Aligned,tangent*t,tangent*(1-t)
    copy(out[segment+3:],points[segment+2:])
    copy(out,points[:segment])
    out[segment],out[segment+1],out[segment+2]=a,middle,b
    return n+1
}

// A path through its points sampled by length: the points and, between two,
// more on its curve (path_at) about piece apart, or farther when out cannot
// hold that many, all with automatic tangents. Returns how many it wrote: zero for
// fewer than two points, a piece that is not above zero, or an out with no room
// for one more sample than the points.
path_sample :: proc "contextless" (points:[]Path_Point,piece:f32,out:[]Path_Point) -> int {
    // About as long as a segment is: straight, or, with a tangent given, which
    // may carry it far from there, between that and its Bezier polygon.
    long :: proc "contextless" (points:[]Path_Point,i:int) -> f32 #no_bounds_check {
        a,m0,b,m1:=path_segment(points,i)
        straight:=linalg.length(b-a)
        if points[i].tangent==.Auto && points[i+1].tangent==.Auto {return straight}
        return 0.5*(straight+(linalg.length(m0)+linalg.length(3*(b-a)-m0-m1)+linalg.length(m1))/3)
    }
    n:=len(points)
    room:=len(out)-n
    if n<2 || room<1 || !(piece>0) {return 0}
    whole:f32
    for i in 0..<n-1 {whole+=long(points,i)}
    // Each span takes at most one piece more than its share, so the pieces fit.
    piece:=max(piece,whole/f32(room))
    count:=0
    for i in 0..<n-1 {
        steps:=clamp(int(min(math.ceil(long(points,i)/piece),1<<30)),1,len(out)-1-count-(n-2-i))
        for k in 0..<steps {
            out[count],_=path_at(points,i,f32(k)/f32(steps))
            count+=1
        }
    }
    out[count]=points[n-1]
    out[count].tangent,out[count].arrive,out[count].leave=.Auto,{},{}
    return count+1
}

// The box of the curve of a path (path_at) from points[segment] to the next, as
// small as holds it: its ends and where each axis turns between them. Zero for
// a segment the points do not have.
path_segment_box :: proc "contextless" (points:[]Path_Point,segment:int) -> Aabb {
    a,m0,b,m1:=path_segment(points,segment)
    box:=Aabb{vec3_min(a,b),vec3_max(a,b)}
    for axis in 0..<3 {
        // from + out t + c2 t^2 + c3 t^3 turns where its derivative is zero. In f64: the squares of any f32 fit.
        from,to,out,into:=f64(a[axis]),f64(b[axis]),f64(m0[axis]),f64(m1[axis])
        c2,c3:=3*(to-from)-2*out-into,2*(from-to)+out+into
        square:=c2*c2-3*c3*out
        if !(square>0) {continue}
        q:=-(c2+math.copy_sign(math.sqrt(square),c2))
        for t in ([2]f64{q/(3*c3),out/q}) {
            if !(t>0 && t<1) {continue}
            turn:=f32(from+t*(out+t*(c2+t*c3)))
            box.min[axis],box.max[axis]=min(box.min[axis],turn),max(box.max[axis],turn)
        }
    }
    return box
}

// The box of the curve of a path, as wide as the path on each side.
path_box :: proc "contextless" (points:[]Path_Point) -> Aabb {
    box:=path_segment_box(points,0)
    for i in 0..<len(points)-1 {
        half:=max(points[i].width,points[i+1].width)*0.5
        span:=path_segment_box(points,i)
        box=aabb_merge(box,{span.min-{half,0,half},span.max+{half,0,half}})
    }
    return box
}

// How far inside the loop of points a place (x, z) is, seen from above, m:
// below 0 outside it. The loop goes straight from each point to the next and
// from the last back to the first, either way round; scale multiplies x and z
// of every point. -max(f32) for fewer than three points or a place that is not
// finite.
loop_depth :: proc "contextless" (points:[]Path_Point,x,z:f32,scale:=[2]f32{1,1}) -> f32 #no_bounds_check {
    n:=len(points)
    if n<3 || !(abs(x)<=max(f32) && abs(z)<=max(f32)) {return -max(f32)}
    inside:=false
    nearest:=max(f32)
    a:=points[n-1].position.xz*scale
    for p in points {
        b:=p.position.xz*scale
        if (a.y>z)!=(b.y>z) && x<a.x+(b.x-a.x)*(z-a.y)/(b.y-a.y) {inside=!inside}
        d:=b-a
        f:=clamp(((x-a.x)*d.x+(z-a.y)*d.y)/max(d.x*d.x+d.y*d.y,1e-30),0,1)
        off:=[2]f32{x,z}-a-d*f
        nearest=min(nearest,off.x*off.x+off.y*off.y)
        a=b
    }
    d:=math.sqrt(nearest)
    return inside?d:-d
}

// Twice the area the loop of points closes seen from above, m2, with the sign
// of the way round it goes: above 0 when it turns from +X toward +Z, so the
// outward side of the edge from a to b is (b-a).z, -(b-a).x times the sign.
loop_area :: proc "contextless" (points:[]Path_Point) -> f32 #no_bounds_check {
    if len(points)<3 {return 0}
    twice:f32
    a:=points[len(points)-1].position
    for p in points {
        twice+=a.x*p.position.z-a.z*p.position.x
        a=p.position
    }
    return twice
}

// Arc length table: lengths[i] is the length of the curve from its start to
// sample i, for points sampled at even steps of the parameter. Both slices
// have the same length. Returns the total length.
arc_table_build :: proc "contextless" (points:[]$V/[$N]f32,lengths:[]f32) -> f32 {
    total:f32
    for i in 0..<min(len(points),len(lengths)) {
        if i>0 {total+=linalg.length(points[i]-points[i-1])}
        lengths[i]=total
    }
    return total
}
// The parameter, from 0 to 1, at which the curve has run `distance`: what
// moves something along a curve at constant speed.
arc_table_parameter :: proc "contextless" (lengths:[]f32,distance:f32) -> f32 {
    last:=len(lengths)-1
    if last<1 || distance<=0 {return 0}
    if distance>=lengths[last] {return 1}
    low,high:=0,last
    for high-low>1 {
        middle:=(low+high)>>1
        if lengths[middle]<=distance {low=middle} else {high=middle}
    }
    span:=lengths[high]-lengths[low]
    within:=(distance-lengths[low])/span if span>0 else 0
    return (f32(low)+within)/f32(last)
}
// The length run at parameter t; 0 for a NaN t.
arc_table_distance :: proc "contextless" (lengths:[]f32,t:f32) -> f32 {
    last:=len(lengths)-1
    if last<1 || !(t>0) {return 0}
    if t>=1 {return lengths[last]}
    position:=t*f32(last)
    index:=min(int(position),last-1)
    return lengths[index]+(lengths[index+1]-lengths[index])*(position-f32(index))
}
