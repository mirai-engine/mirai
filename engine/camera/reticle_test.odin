package camera

import "core:math"
import "core:testing"
import input "mirai:engine/input"
import render "mirai:engine/render"
import mm "mirai:std/math"

// A reticle steered by the look turns as a view would, stops at the edges of the view whatever its
// aspect and lens, keeps what it points at while the lens widens and is pulled in when it narrows,
// and turns with the camera it is aimed from; values that are not finite are left out.
@(test)
a_reticle_points_where_the_view_shows_it :: proc(t:^testing.T) {
    FOV :: f32(1.0)
    half:=math.tan(FOV/2)
    // The horizontal and vertical angle of a direction from a camera that looks along -Z.
    angles :: proc(d:[3]f32) -> [2]f32 {return {math.atan2(d.x,-d.z),math.atan2(d.y,-d.z)}}
    Case :: struct {name:string,at,look:[2]f32,fov,aspect:f32,angle,screen:[2]f32}
    cases:=[]Case{
        {name="a step right and down",look={10,-5},fov=FOV,aspect=1,angle={10*input.LOOK_SPEED,-5*input.LOOK_SPEED},
         screen={math.tan(10*input.LOOK_SPEED)/half,math.tan(-5*input.LOOK_SPEED)/half}},
        {name="wide, past the right edge",look={1e5,0},fov=FOV,aspect=16.0/9,angle={math.atan(half*16.0/9),0},screen={1,0}},
        {name="square, past the right edge",look={1e5,0},fov=FOV,aspect=1,angle={FOV/2,0},screen={1,0}},
        {name="tall, past the bottom",look={0,-1e5},fov=FOV,aspect=0.5,angle={0,-FOV/2},screen={0,-1}},
        {name="widened, it stays",at={math.tan(f32(0.4)),0},fov=1.6,aspect=1,angle={0.4,0},screen={math.tan(f32(0.4))/math.tan(f32(0.8)),0}},
        {name="narrowed, it is pulled in",at={math.tan(f32(0.4)),0},fov=0.6,aspect=1,angle={0.3,0},screen={1,0}},
        {name="lens 0 is the default lens",look={-1e5,0},fov=0,aspect=1,angle={-render.CAMERA_DEFAULT.fov/2,0},screen={-1,0}},
        {name="not finite",at={math.nan_f32(),0},look={math.inf_f32(1),math.nan_f32()},fov=FOV,aspect=math.nan_f32(),angle={0,0}},
    }
    for c in cases {
        at:=reticle_steer(c.at,c.look,c.fov,c.aspect)
        got:=angles(reticle_direction(at,mm.QUAT_IDENTITY))
        testing.expectf(t,abs(got.x-c.angle.x)<1e-5 && abs(got.y-c.angle.y)<1e-5,"%s: it points at %v, not %v",c.name,got,c.angle)
        screen:=reticle_screen(at,c.fov,c.aspect)
        testing.expectf(t,abs(screen.x-c.screen.x)<1e-5 && abs(screen.y-c.screen.y)<1e-5,"%s: it is drawn at %v, not %v",c.name,screen,c.screen)
    }
    // From a camera turned a quarter to the left, the center is along -X, and a step right toward -Z.
    left:=mm.quat_axis_angle({0,1,0},math.PI/2)
    center:=reticle_direction({},left)
    testing.expectf(t,abs(center.x+1)<1e-6 && abs(center.y)<1e-6 && abs(center.z)<1e-6,"the center: %v",center)
    right:=reticle_direction(reticle_steer({},{10,0},FOV,1),left)
    testing.expectf(t,right.z<0 && abs(math.atan2(-right.z,-right.x)-10*input.LOOK_SPEED)<1e-5,"a step right: %v",right)
}
