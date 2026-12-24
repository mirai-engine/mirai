package mirai_physics

import cmath "core:math"
import math "mirai:std/math"

// The liquid in a vessel: a solid of revolution about the vertical through the position of the fluid, whose
// profile gives the radius of the inside (x of each point) at each height over its floor (y), bottom up, as a
// glass, a bottle or a crucible. The fluid holds a volume of liquid, not a level: the level is the height
// that holds it (vessel_level), so a liquid that expands as it warms rises and its mass stays. Between two
// points the inside is a frustum, whose volume to a height t over its lower point is
//     V(t) = pi (r0^2 t + r0 s t^2 + s^2 t^3 / 3), s = dr/dy,
// the integral of pi r(y)^2. The profile widens and then narrows, never widens again (a glass, a bottle with
// its neck): the liquid at each distance from the axis is one stretch of height (vessel_span), the column the
// readers of fluid_spot share (of a box, its distance along x). Upright only: a vessel that moves sloshes (fluid_slosh.odin), and one that tilts
// keeps its liquid level with it.

VESSEL_SIDES :: 8 // of the polygon whose walls clip a body near the wall of a vessel (fluid_terms)

// Whether a profile is one a vessel can have: 2 to FLUID_PATH_POINTS finite points, each higher than the one
// before, with radii at or above 0 and some above it, that widen and then narrow.
@(private)
vessel_profile_valid :: proc "contextless" (points:[]Path_Point) -> bool {
    if len(points)<2 || len(points)>FLUID_PATH_POINTS {return false}
    narrowing:=false
    wide:=false
    for p,i in points {
        if !finite(p.position) || !(p.position.x>=0) {return false}
        wide||=p.position.x>0
        if i==0 {continue}
        before:=points[i-1].position
        if !(p.position.y>before.y) {return false}
        if p.position.x<before.x {narrowing=true} else if p.position.x>before.x && narrowing {return false}
    }
    return wide
}

// A box (Fluid_Desc.box over 0) is a prism instead: its section at each height a rectangle 2 x wide along x and
// 2 box deep along z, so its profile's x is half its width, with the same rule (a tank with chamfers at its floor
// and its top widens and then narrows). Between two points its volume to t is 4 box (r0 t + s t^2 / 2). A block on
// its floor (Fluid_Desc.obstacle) across its depth takes its own volume from it, and a gate (Fluid_Desc.gate), a
// wall across it at an x, holds the liquid on its -x side until it is lifted: the tanks of a dam break. Its
// sloshing as Mechanical is Dodge's rectangular tank (fluid_slosh.odin: slosh_box_mode).

// Whether the box, obstacle and gate of a description are ones a vessel can have: a box only of a vessel, finite;
// an obstacle, a gate and a roll (under 90 degrees) only of a box, the obstacle from x [0] under [1]; and a box that sloshes as Mechanical
// rides no body (the pull of its slosh masses on a carrier is the cylinder's: fluid_carried.odin).
@(private)
vessel_box_valid :: proc "contextless" (d:Fluid_Desc) -> bool {
    if !(d.box>=0 && d.box<=max(f32)) || d.box>0 && d.shape!=.Vessel {return false}
    if !finite(Vec3(d.obstacle)) || !(d.gate>=-max(f32) && d.gate<=max(f32)) {return false}
    if !(abs(d.tilt)<0.5*cmath.PI) {return false}
    if d.box==0 {return d.obstacle[2]==0 && d.gate==0 && !d.gate_open && d.tilt==0}
    if d.obstacle[2]<0 || d.obstacle[2]>0 && !(d.obstacle[1]>d.obstacle[0]) {return false}
    return d.motion!=.Mechanical || d.carrier=={}
}

// m3 between the floor and a height over it (clamped to the profile): of a solid of revolution, or of a box of
// that half depth less its obstacle.
@(private)
vessel_volume_to :: proc "contextless" (points:[]Path_Point,height:f64,box:f32=0,obstacle:=[3]f32{}) -> f64 {
    total:f64
    for i in 0..<len(points)-1 {
        a,b:=points[i].position,points[i+1].position
        y0,y1:=f64(a.y)-f64(points[0].position.y),f64(b.y)-f64(points[0].position.y)
        if height<=y0 {break}
        t:=min(height,y1)-y0
        r0:=f64(a.x)
        s:=(f64(b.x)-r0)/(y1-y0)
        if box>0 {
            total+=4*f64(box)*(r0*t+s*t*t/2)
        } else {
            total+=cmath.PI*(r0*r0*t+r0*s*t*t+s*s*t*t*t/3)
        }
    }
    if box>0 && obstacle[2]>0 {total-=2*f64(box)*f64(obstacle[1]-obstacle[0])*min(height,f64(obstacle[2]))}
    return max(total,0)
}

// m3 a vessel of that profile holds to its rim.
vessel_capacity :: proc "contextless" (points:[]Path_Point,box:f32=0,obstacle:=[3]f32{}) -> f32 {
    return f32(vessel_volume_to(points,f64(points[len(points)-1].position.y)-f64(points[0].position.y),box,obstacle))
}

// The height over the floor that holds `volume` m3: by halves, to the bits of an f32 of the height of the
// profile, in the same steps on every machine; the rim when it holds more than the vessel.
@(private)
vessel_level :: proc "contextless" (points:[]Path_Point,volume:f32,box:f32=0,obstacle:=[3]f32{}) -> f32 {
    rim:=f64(points[len(points)-1].position.y)-f64(points[0].position.y)
    if !(volume>0) {return 0}
    if f64(volume)>=vessel_volume_to(points,rim,box,obstacle) {return f32(rim)}
    lo,hi:=f64(0),rim
    for _ in 0..<48 {
        mid:=0.5*(lo+hi)
        if vessel_volume_to(points,mid,box,obstacle)<f64(volume) {lo=mid} else {hi=mid}
    }
    return f32(0.5*(lo+hi))
}

// The height the liquid of a box stands to behind its gate: its volume over the floor from the -x wall to the
// gate, the wall taken upright there as at the floor (declared), up to the rim.
@(private)
vessel_dam_level :: proc "contextless" (points:[]Path_Point,volume,box,gate:f32) -> f32 {
    rim:=points[len(points)-1].position.y-points[0].position.y
    width:=gate+points[0].position.x
    if !(box>0) || !(width>0) {return 0}
    return min(volume/(2*box*width),rim)
}

// The radius of the inside at a height over the floor, and how it changes with height there (dr/dy); of the
// lowest segment under the floor and of the highest over the rim.
@(private)
vessel_radius :: proc "contextless" (points:[]Path_Point,height:f32) -> (radius,slope:f32) {
    y:=height+points[0].position.y
    for i in 0..<len(points)-1 {
        a,b:=points[i].position,points[i+1].position
        if y>b.y && i<len(points)-2 {continue}
        slope=(b.x-a.x)/(b.y-a.y)
        return max(a.x+slope*(y-a.y),0),slope
    }
    return points[0].position.x,0
}

// The stretch of heights over the floor, up to the level, where the inside reaches `away` m from the axis:
// from where the profile widens past it to where it narrows under it. False where it reaches nowhere under
// the level.
@(private)
vessel_span :: proc "contextless" (points:[]Path_Point,away,level:f32) -> (lo,hi:f32,ok:bool) {
    floor:=points[0].position.y
    lo,hi=max(f32),-max(f32)
    for i in 0..<len(points)-1 {
        a,b:=points[i].position,points[i+1].position
        in_a,in_b:=a.x>=away,b.x>=away
        if !in_a && !in_b {continue}
        // Where along the segment the radius crosses `away`.
        cross:=a.y
        if in_a!=in_b {cross=a.y+(away-a.x)/(b.x-a.x)*(b.y-a.y)}
        start:=in_a?a.y:cross
        end:=in_b?b.y:cross
        lo,hi=min(lo,start-floor),max(hi,end-floor)
    }
    hi=min(hi,level)
    return lo,hi,lo<hi
}

// The walls of the inside of a vessel that clip a body whose center of mass is at `com`: the sides of a regular
// polygon of VESSEL_SIDES sides with the area of the circle of the inside at that height (between the floor
// and the level) that come within reach of it, each leaning as the profile does there. The polygon is
// convex, so any of its sides cuts only what is outside it: a body on the axis of a narrow glass meets all of
// them, one by its wall the nearest. Returns how many.
@(private)
vessel_walls :: proc "contextless" (f:^Fluid,points:[]Path_Point,com:Vec3,reach:f32,out:^[VESSEL_SIDES]Plane) -> int #no_bounds_check {
    floor:=f.position.y-f.depth
    at:=clamp(com.y-floor,0,f.depth)
    radius,slope:=vessel_radius(points,at)
    // A box: its four walls, the two across x leaning as the profile does.
    if f.box>0 {
        lean:=cmath.sqrt(1+slope*slope)
        count:=0
        for side in ([4][3]f32{{1,0,0},{-1,0,0},{0,0,1},{0,0,-1}}) {
            normal,d:=Vec3(side),f32(0)
            if side.x!=0 {
                d=(side.x*f.position.x+radius-slope*(floor+at))/lean
                normal=Vec3{side.x,-slope,0}/lean
            } else {
                d=side.z*f.position.z+f.box
            }
            if !(d-(normal.x*com.x+normal.y*com.y+normal.z*com.z)<reach) {continue}
            out[count]={normal,d}
            count+=1
        }
        return count
    }
    // pi r^2 = n a^2 tan(pi/n), a the apothem.
    half_sin,half_cos:=math.sincos_det(cmath.PI/VESSEL_SIDES)
    apothem:=radius*cmath.sqrt(cmath.PI*half_cos/(VESSEL_SIDES*half_sin))
    lean:=cmath.sqrt(1+slope*slope)
    count:=0
    for i in 0..<VESSEL_SIDES {
        s,c:=math.sincos_det(2*cmath.PI*f32(i)/VESSEL_SIDES)
        // Outward along (c, s) on the ground, at the apothem from the axis: e.p <= e.axis + apothem.
        d:=c*f.position.x+s*f.position.z+apothem
        if !(d-(c*com.x+s*com.z)<reach) {continue}
        // Leaning out as the profile widens: e.p - slope y <= d - slope y_at.
        out[count]={Vec3{c,-slope,s}/lean,(d-slope*(floor+at))/lean}
        count+=1
    }
    return count
}
