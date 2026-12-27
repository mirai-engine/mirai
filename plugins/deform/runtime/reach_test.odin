package deform

import "core:math"
import "core:math/linalg"
import "core:testing"
import mm "mirai:std/math"

// The equations of deform.comp.slang, without the pin, which only holds a shape back.
@(private="file")
shaped :: proc(kind:Deform_Kind,p,axis,direction,low,high:[3]f32,amplitude,wavelength,phase:f32) -> [3]f32 {
    TURN :: f32(math.TAU)
    center,size:=0.5*(low+high),linalg.max(high-low,1e-5)
    along:=linalg.dot(p-center,axis)
    extent:=max(linalg.dot(linalg.abs(axis),size),1e-5)
    height:=clamp(along/extent+0.5,0,1)
    radial:=p-center-axis*along
    switch kind {
    case .Wave:
        across:=linalg.dot(p-center,linalg.cross(axis,direction))/wavelength
        waves:=along/wavelength
        return p+direction*amplitude*(math.sin(TURN*(waves-phase))+0.3*math.sin(TURN*(1.9*waves+0.8*across-1.6*phase)))
    case .Sway:
        bend:=amplitude*(0.5+0.35*math.sin(TURN*phase)+0.15*math.sin(TURN*(2.7*phase+0.2)))*height*height
        return p+direction*bend-axis*(bend*bend/max(2*height*extent,1e-4))
    case .Twist:
        angle:=amplitude*height*math.cos(TURN*phase)
        return center+axis*along+mm.quat_rotate(mm.quat_axis_angle(axis,angle),radial)
    case .Ripple:
        return p+axis*amplitude*math.sin(TURN*(linalg.length(radial)/wavelength-phase))
    }
    return p
}

// No vertex of a mesh goes farther than the reach of its shape, whatever the mesh, the axis and the
// moment, and some goes most of the way: the bounds are not much wider than it needs. A twist
// reaches by the size of what turns, not by its radians.
@(test)
the_reach_of_a_shape_holds_every_vertex_and_little_more :: proc(t:^testing.T) {
    cases:=[?]struct {name:string,kind:Deform_Kind,axis,direction,low,high:[3]f32,amplitude:f32}{
        {"a flag",.Wave,{1,0,0},{0,0,1},{0,-1,-0.01},{3,1,0.01},0.2},
        {"a mast",.Sway,{0,1,0},{1,0,0},{-0.1,0,-0.1},{0.1,8,0.1},1},
        {"a plant bent past its own height",.Sway,{0,1,0},{1,0,0},{-0.1,0,-0.1},{0.1,1,0.1},2},
        {"a tower twisted a little",.Twist,{0,1,0},{1,0,0},{-5,0,-5},{5,30,5},0.3},
        {"a tower twisted over a turn",.Twist,{0,1,0},{1,0,0},{-5,0,-5},{5,30,5},7},
        {"a leaning bar",.Twist,linalg.normalize([3]f32{1,1,0}),{0,0,1},{-1,-2,-0.5},{1,2,0.5},1},
        {"water",.Ripple,{0,1,0},{1,0,0},{-4,-0.1,-4},{4,0.1,4},0.15},
    }
    STEPS,PHASES :: 9,200
    for c in cases {
        reach:=deform_reach(c.kind,c.axis,c.amplitude,c.low,c.high)
        farthest:f32
        for phase in 0..<PHASES {
            for i in 0..<STEPS*STEPS*STEPS {
                share:=[3]f32{f32(i%STEPS),f32(i/STEPS%STEPS),f32(i/STEPS/STEPS)}/(STEPS-1)
                p:=c.low+(c.high-c.low)*share
                moved:=shaped(c.kind,p,c.axis,c.direction,c.low,c.high,c.amplitude,1.7,f32(phase)*0.05)
                farthest=max(farthest,linalg.length(moved-p))
            }
        }
        testing.expectf(t,farthest<=reach*1.001 && farthest>=reach*0.65,"%s goes %v, its reach is %v",c.name,farthest,reach)
    }
}
