package geom

import "core:math"

// The steps a distance travels from where it is known (distances_widen): what
// changes at a point of the lattice changes none farther away.
DISTANCE_STEPS :: 7

// Widens a lattice of signed distances that stop at narrow from their surface
// up to wide: values, extent points a side, X contiguous, then Y and Z, step
// apart. A point nearer than narrow keeps its value; any other, which is never
// nearer, takes the distance its neighbors on the lattice give it, as one grows
// by one for each one away, those past the surface below zero. A pass reads the
// pass before alone, so a value follows from the points within DISTANCE_STEPS
// of it: part of a lattice comes out as in the whole. low, high: the points
// whose distances are wanted; the others may come out short of theirs. room: 2
// values a point.
distances_widen :: proc "contextless" (values:[]f32,extent,low,high:[3]int,step,narrow,wide:f32,room:[]f32) #no_bounds_check {
    count:=extent.x*extent.y*extent.z
    if len(values)<count || len(room)<2*count {return}
    // Signed; what was not reached yet is at wide.
    from,to:=room[:count],room[count:2*count]
    for value,i in values[:count] {from[i]=abs(value)<narrow?value:value<0?-wide:wide;to[i]=from[i]}
    row:=extent.x
    for pass in 0..<DISTANCE_STEPS {
        // Only what the passes after it take to the points wanted.
        a,b:[3]int
        for axis in 0..<3 {a[axis],b[axis]=max(low[axis]-DISTANCE_STEPS+1+pass,0),min(high[axis]+DISTANCE_STEPS-1-pass,extent[axis]-1)}
        for z in a.z..=b.z {
            back,front:=z>0?-row*extent.y:0,z<extent.z-1?row*extent.y:0
            for y in a.y..=b.y {
                down,up:=y>0?-row:0,y<extent.y-1?row:0
                first:=row*(y+extent.y*z)
                for x in a.x..=b.x {
                    at:=first+x
                    value:=values[at]
                    if abs(value)<narrow {continue}
                    // From the side of the surface it is on; a neighbor past it tells how near that is.
                    side:=f32(value<0?-1:1)
                    left,right:=from[at-int(x>0)]*side,from[at+int(x<row-1)]*side
                    below,above:=from[at+down]*side,from[at+up]*side
                    behind,ahead:=from[at+back]*side,from[at+front]*side
                    near:=[3]f32{min(left,right),min(below,above),min(behind,ahead)}
                    least:=min(near.x,near.y,near.z)
                    if least>=wide {continue}
                    if least<0 {for &n in near {n=max(n,-narrow)}}
                    to[at]=side*clamp(distance_beside(near,step),narrow,wide)
                }
            }
        }
        from,to=to,from
    }
    copy(values[:count],from)
}

// The distance of a point whose nearest neighbor along each axis is at those
// of near, step away: that whose slope over them is one.
@(private="file")
distance_beside :: #force_inline proc "contextless" (near:[3]f32,step:f32) -> f32 {
    a,b,c:=near.x,near.y,near.z
    if a>b {a,b=b,a}
    if b>c {b,c=c,b}
    if a>b {a,b=b,a}
    if a+step<=b {return a+step}
    two:=(a+b+math.sqrt(2*step*step-(a-b)*(a-b)))*0.5
    if two<=c {return two}
    sum:=a+b+c
    return (sum+math.sqrt(max(sum*sum-3*(a*a+b*b+c*c-step*step),0)))/3
}

// What a coarser lattice keeps of a field of signed distances of size samples,
// unit apart, at sample p: its value within narrow, and the sample half a cell
// under the surface beside it. known false past narrow, or where the field is
// flat, which stopped at a band of its own: narrow, by its side. At an end of
// the field it keeps the value whatever is there, as another may go on from it.
distance_point :: proc(p,size:[3]int,unit,narrow:f32,user:rawptr,value:proc(user:rawptr,p:[3]int) -> f32) -> (distance:f32,under:[3]int,known:bool) {
    held:=value(user,p)
    distance=held<0?-narrow:narrow
    if !(abs(held)<narrow) {return}
    slope:[3]f32
    end:=false
    for axis in 0..<3 {
        a,b:=p,p
        a[axis],b[axis]=max(p[axis]-1,0),min(p[axis]+1,size[axis]-1)
        slope[axis]=value(user,b)-value(user,a)
        end||=p[axis]==0 || p[axis]==size[axis]-1
    }
    length:=math.sqrt(slope.x*slope.x+slope.y*slope.y+slope.z*slope.z)
    known=length>0
    if known || end {distance=held}
    if !known {return}
    for axis in 0..<3 {under[axis]=clamp(int(math.round(f32(p[axis])-slope[axis]/length*(held/unit+0.5))),0,size[axis]-1)}
    return
}
