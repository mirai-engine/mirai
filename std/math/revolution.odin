package mirai_math

import "core:math"
import "core:math/linalg"

// A solid of revolution: every point within radius of an axis, up to half
// from its center along it (a cylinder) or, with caps, within radius of that
// stretch of the axis (a capsule; with half 0, a sphere). It is convex, so a
// line has at most one stretch inside it. The volumes of the engine and the
// fluids of the physics are one, and shape_interval.slang its twin on the GPU.
Revolution :: struct {
    center,axis:Vec3, // axis: of length 1
    radius,half:f32,
    caps:b32,
}

// How far inside it a point is: below 0 outside, max(f32) under 0 where a
// value is not a number. To the border, but outside the rim of a cylinder,
// where it is to the nearer of its side and its end.
revolution_depth :: proc "contextless" (s:Revolution,p:Vec3) -> f32 {
    q:=p-s.center
    y:=linalg.dot(q,s.axis)
    if s.caps {
        d:=s.radius-linalg.length(q-s.axis*clamp(y,-s.half,s.half))
        return d==d?d:-max(f32)
    }
    side,end:=s.radius-linalg.length(q-s.axis*y),s.half-abs(y)
    if side!=side || end!=end {return -max(f32)}
    return min(side,end)
}

// The stretch of a line inside it, in lengths of direction from origin; from
// above to where it misses it.
revolution_interval :: proc "contextless" (s:Revolution,origin,direction:Vec3) -> (from,to:f32) {
    MISS_FROM,MISS_TO :: f32(1),f32(0)
    ball :: proc "contextless" (o,d:Vec3,radius:f32) -> (from,to:f32) {
        dd:=max(linalg.dot(d,d),1e-30)
        middle:=-linalg.dot(o,d)/dd
        nearest:=o+d*middle
        left:=radius*radius-linalg.dot(nearest,nearest)
        if !(left>=0) {return MISS_FROM,MISS_TO}
        reach:=math.sqrt(left/dd)
        return middle-reach,middle+reach
    }
    tube :: proc "contextless" (o,d,axis:Vec3,radius,half:f32) -> (from,to:f32) {
        y,dy:=linalg.dot(o,axis),linalg.dot(d,axis)
        across,run:=o-axis*y,d-axis*dy
        from,to=-max(f32),max(f32)
        if dd:=linalg.dot(run,run);dd>1e-12*linalg.dot(d,d) {
            from,to=ball(across,run,radius)
            if from>to {return}
        } else if !(linalg.dot(across,across)<=radius*radius) {return MISS_FROM,MISS_TO}
        if abs(dy)>1e-20 {
            a,b:=(-half-y)/dy,(half-y)/dy
            return max(from,min(a,b)),min(to,max(a,b))
        }
        if !(abs(y)<=half) {return MISS_FROM,MISS_TO}
        return
    }
    o:=origin-s.center
    if !s.caps {return tube(o,direction,s.axis,s.radius,s.half)}
    // Its three parts overlap in one stretch: a capsule is convex.
    from,to=ball(o+s.axis*s.half,direction,s.radius)
    if !(s.half>0) {return}
    for part in 0..<2 {
        a,b:f32
        if part==0 {a,b=ball(o-s.axis*s.half,direction,s.radius)} else {a,b=tube(o,direction,s.axis,s.radius,s.half)}
        if a>b {continue}
        if from>to {from,to=a,b} else {from,to=min(from,a),max(to,b)}
    }
    return
}

revolution_volume :: proc "contextless" (s:Revolution) -> f32 {
    return math.PI*s.radius*s.radius*(2*s.half+(s.caps?4.0/3*s.radius:0))
}

// The box around it.
revolution_bounds :: proc "contextless" (s:Revolution) -> Aabb {
    reach:Vec3
    for a,i in s.axis {reach[i]=abs(a)*s.half+(s.caps?s.radius:s.radius*math.sqrt(max(1-a*a,0)))}
    return {s.center-reach,s.center+reach}
}

// Whether it meets a box; touching counts.
revolution_overlaps_aabb :: proc "contextless" (s:Revolution,box:Aabb) -> bool {
    if !(s.radius>=0 && s.half>=0) {return false}
    if s.caps {return aabb_overlaps(revolution_bounds(s),box) && segment_aabb_distance2(s.center-s.axis*s.half,s.center+s.axis*s.half,box)<=s.radius*s.radius}
    return cone_overlaps_aabb({s.center,s.axis,s.half,s.radius,s.radius},box)
}

// The square of the least distance from a segment to a box.
segment_aabb_distance2 :: proc "contextless" (a,b:Vec3,box:Aabb) -> f32 {
    d:=b-a
    past :: #force_inline proc "contextless" (p:Vec3,box:Aabb) -> Vec3 {return linalg.max(p-box.max,Vec3{})-linalg.max(box.min-p,Vec3{})}
    // Half the derivative of that square along the segment, which only grows
    // and is straight between the places where a face of the box is crossed.
    slope :: #force_inline proc "contextless" (a,d:Vec3,t:f32,box:Aabb) -> f32 {return linalg.dot(past(a+d*t,box),d)}
    low,high:=f32(0),f32(1)
    if slope(a,d,0,box)>=0 {high=0} else if slope(a,d,1,box)<=0 {low=1} else {
        for i in 0..<3 {
            if d[i]==0 {continue}
            for t in ([2]f32{(box.min[i]-a[i])/d[i],(box.max[i]-a[i])/d[i]}) {
                if !(t>low && t<high) {continue}
                if slope(a,d,t,box)<=0 {low=t} else {high=t}
            }
        }
        from,to:=slope(a,d,low,box),slope(a,d,high,box)
        if to>from {low=clamp(low-from*(high-low)/(to-from),low,high)}
        high=low
    }
    out:=past(a+d*min(low,high),box)
    if low==1 {out=past(b,box)}
    return linalg.dot(out,out)
}

// The planes that touch it around a point (n of length 1 outward, dot(n,p)=d):
// the first touches it where it is nearest to the point, the rest close it
// from the other sides. What the planes hold is it near that place.
Revolution_Plane :: struct {n:Vec3,d:f32}
REVOLUTION_PLANES :: 7
revolution_planes :: proc "contextless" (s:Revolution,p:Vec3) -> (planes:[REVOLUTION_PLANES]Revolution_Plane,count:int) {
    add :: #force_inline proc "contextless" (planes:^[REVOLUTION_PLANES]Revolution_Plane,count:^int,n,touch:Vec3) {
        planes[count^]={n,linalg.dot(n,touch)}
        count^+=1
    }
    q:=p-s.center
    y:=linalg.dot(q,s.axis)
    across:=q-s.axis*y
    u:=linalg.length(across)>1e-6*s.radius?linalg.normalize(across):linalg.normalize(linalg.cross(s.axis,abs(s.axis.x)<0.7?Vec3{1,0,0}:Vec3{0,1,0}))
    v:=linalg.cross(s.axis,u)
    if s.caps && abs(y)>s.half {
        end:=s.axis*(y>0?s.half:-s.half)
        if n:=q-end;linalg.length(n)>1e-6*s.radius {
            n=linalg.normalize(n)
            add(&planes,&count,n,s.center+end+n*s.radius)
        }
    }
    for n in ([4]Vec3{u,-u,v,-v}) {add(&planes,&count,n,s.center+n*s.radius)}
    for n in ([2]Vec3{s.axis,-s.axis}) {add(&planes,&count,n,s.center+n*(s.half+(s.caps?s.radius:0)))}
    return
}

// A cone cut flat at both ends: around an axis, from half before its center,
// bottom wide, to half after it, top wide (0 at a tip).
Cone :: struct {
    center,axis:Vec3, // axis: of length 1
    half,bottom,top:f32,
}

// Whether it has some volume and no value of its sizes is out of range.
cone_valid :: proc "contextless" (s:Cone) -> bool {
    return s.half>0 && s.half<=max(f32) && s.bottom>=0 && s.top>=0 && max(s.bottom,s.top)>0 && max(s.bottom,s.top)<=max(f32)
}

// Metres from a point inside to its border, below 0 outside; -max(f32) for
// one without volume or where a value is not a number.
// After sdCappedCone (MIT, © Inigo Quilez), https://iquilezles.org/articles/distfunctions.
cone_depth :: proc "contextless" (s:Cone,p:Vec3) -> f32 {
    if !cone_valid(s) {return -max(f32)}
    q:=p-s.center
    y:=linalg.dot(q,s.axis)
    x:=linalg.length(q-s.axis*y)
    // To its nearer end, and to its side.
    end:=Vec2{x-min(x,y<0?s.bottom:s.top),abs(y)-s.half}
    along:=Vec2{s.top-s.bottom,2*s.half}
    rim:=Vec2{s.top,s.half}
    side:=Vec2{x,y}-rim+along*clamp(linalg.dot(rim-Vec2{x,y},along)/linalg.dot(along,along),0,1)
    d:=math.sqrt(min(linalg.dot(end,end),linalg.dot(side,side)))
    if d!=d {return -max(f32)}
    return side.x<0 && end.y<0?d:-d
}

cone_volume :: proc "contextless" (s:Cone) -> f32 {
    return math.PI*2.0/3*s.half*(s.bottom*s.bottom+s.bottom*s.top+s.top*s.top)
}

// The box around it.
cone_bounds :: proc "contextless" (s:Cone) -> Aabb {
    across:Vec3
    for a,i in s.axis {across[i]=math.sqrt(max(1-a*a,0))}
    low,high:=s.center-s.axis*s.half,s.center+s.axis*s.half
    return {linalg.min(low-across*s.bottom,high-across*s.top),linalg.max(low+across*s.bottom,high+across*s.top)}
}

// Whether it meets a box; touching counts.
cone_overlaps_aabb :: proc "contextless" (s:Cone,box:Aabb) -> bool {
    if !(s.half>=0 && s.bottom>=0 && s.top>=0) || !aabb_overlaps(cone_bounds(s),box) {return false}
    // How far past its side the part of the box between its two ends stays: not at
    // all where the axis goes through that part, else the least of it is on an
    // edge of a face of the box cut at both ends.
    a:=s.center-box.min
    from,to:=-s.half,s.half
    for axis,i in s.axis {
        low,high:=-a[i],box.max[i]-s.center[i]
        if abs(axis)<1e-20 {
            if low>0 || high<0 {from,to=1,0}
            continue
        }
        t0,t1:=low/axis,high/axis
        from,to=max(from,min(t0,t1)),min(to,max(t0,t1))
    }
    if from<=to {return true}
    slope:=s.half>0?(s.top-s.bottom)/(2*s.half):0
    u:=linalg.normalize(linalg.cross(s.axis,abs(s.axis.x)<0.7?Vec3{1,0,0}:Vec3{0,1,0}))
    v:=linalg.cross(s.axis,u)
    for face in 0..<6 {
        // A corner of the face as its place across the axis (x, y) and along it (z).
        polygon:[2][8]Vec3
        fixed:=face>>1
        for corner in 0..<4 {
            p:Vec3
            p[fixed]=face&1!=0?box.max[fixed]:box.min[fixed]
            i,j:=(fixed+1)%3,(fixed+2)%3
            p[i]=corner==1 || corner==2?box.max[i]:box.min[i]
            p[j]=corner>=2?box.max[j]:box.min[j]
            q:=p-s.center
            polygon[0][corner]={linalg.dot(q,u),linalg.dot(q,v),linalg.dot(q,s.axis)}
        }
        count,at:=4,0
        for end in ([2]f32{1,-1}) {
            kept:=0
            for k in 0..<count {
                p,next:=polygon[at][k],polygon[at][(k+1)%count]
                d,e:=end*p.z-s.half,end*next.z-s.half
                if d<=0 {polygon[1-at][kept]=p;kept+=1}
                if (d<=0)!=(e<=0) {polygon[1-at][kept]=p+(next-p)*(d/(d-e));kept+=1}
            }
            count,at=kept,1-at
        }
        for k in 0..<count {
            p,next:=polygon[at][k],polygon[at][(k+1)%count]
            d:=next-p
            run:=max(linalg.dot(d.xy,d.xy),1e-30)
            // Where the edge is nearest to the side, which widens along it by steep for each metre across.
            t,steep:=-linalg.dot(p.xy,d.xy)/run,slope*d.z/math.sqrt(run)
            if steep>=1 {t=1} else if steep<=-1 {t=0} else if steep!=0 {
                t+=linalg.length(p.xy+d.xy*t)*steep/math.sqrt((1-steep*steep)*run)
            }
            off:=p+d*clamp(t,0,1)
            reach:=max(0.5*(s.bottom+s.top)+slope*off.z,0)
            if linalg.dot(off.xy,off.xy)<=reach*reach {return true}
        }
    }
    return false
}
