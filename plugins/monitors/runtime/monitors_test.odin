package monitors

import "core:math"
import "core:testing"
import "mirai:core"
import mm "mirai:std/math"

@(test)
an_image_has_levels_down_to_the_smallest_size :: proc(t:^testing.T) {
    testing.expect_value(t,levels_of(1280,720),LEVELS)
    testing.expect_value(t,levels_of(64,64),3)
    testing.expect_value(t,levels_of(64,16),1)
    testing.expect_value(t,levels_of(4096,4096),LEVELS)
}

@(test)
a_screen_is_as_wide_as_it_is_seen_where_it_is_nearest :: proc(t:^testing.T) {
    view:=core.VIEW_DEFAULT
    view.position,view.rotation,view.fov={0,0,10},1,60*mm.RAD_PER_DEG
    size:=[2]f32{1600,900}
    // A pane four metres wide, ten metres ahead: its nearest point is its middle.
    pane:=mm.Transform{{0,0,0},1,{4,2.25,0.02}}
    pixels,inside:=box_in_view(view,size,pane,{-0.5,-0.5,-0.5},{0.5,0.5,0.5})
    per_metre:=900/(2*math.tan(f32(30*mm.RAD_PER_DEG))*9.99)
    testing.expect(t,inside && abs(pixels-4*per_metre)<1)
    // Twice as near, twice as wide.
    view.position={0,0,5}
    closer,_:=box_in_view(view,size,pane,{-0.5,-0.5,-0.5},{0.5,0.5,0.5})
    testing.expect(t,abs(closer/pixels-9.99/4.99)<0.01)
    // Behind the eye and out to the side it is not seen.
    view.position={0,0,-10}
    _,inside=box_in_view(view,size,pane,{-0.5,-0.5,-0.5},{0.5,0.5,0.5})
    testing.expect(t,!inside)
    view.position={60,0,10}
    _,inside=box_in_view(view,size,pane,{-0.5,-0.5,-0.5},{0.5,0.5,0.5})
    testing.expect(t,!inside)
    // A parallel view sees it the same size from anywhere.
    view.position,view.projection,view.height={0,0,10},.Orthographic,9
    flat,seen:=box_in_view(view,size,pane,{-0.5,-0.5,-0.5},{0.5,0.5,0.5})
    testing.expect(t,seen && abs(flat-400)<0.5)
}

// The pace of a feed: what its screens say, the least of them; for those that say none, more often the
// larger the widest is seen and while its camera moves, and never slower than one that says its own.
@(test)
a_screen_that_says_no_interval_is_drawn_as_often_as_it_is_seen :: proc(t:^testing.T) {
    VIEW :: f32(1600)
    cases:=[?]struct {name:string,screens:[3]i32,pixels:f32,moving:bool,interval:u32}{ // -1: no screen
        {"filling the view",{0,-1,-1},1600,false,1},
        {"a quarter of it",{0,-1,-1},400,false,1},
        {"smaller",{0,-1,-1},399,false,2},
        {"smaller, of a camera that moves",{0,-1,-1},399,true,1},
        {"tiny",{0,-1,-1},60,false,3},
        {"tiny, of a camera that moves",{0,-1,-1},60,true,2},
        {"out of sight",{0,-1,-1},0,false,1},
        {"tiny, every frame because it says so",{1,-1,-1},60,false,1},
        {"filling the view, one of six because it says so",{6,-1,-1},1600,true,6},
        {"the least of those that say one",{6,4,5},1600,false,4},
        {"with one that says none, by how it is seen",{6,0,-1},1600,false,1},
        {"with one that says none, no slower than it",{0,2,-1},60,false,2},
        {"whichever comes first",{2,0,6},60,false,2},
    }
    for c in cases {
        a:=Asked{interval=u32(c.screens[0]),adaptive=c.screens[0]==0,pixels=c.pixels}
        screens:=c.screens
        for interval in screens[1:] {if interval>=0 {asked_join(&a,u32(interval))}}
        got:=interval_of(a,VIEW,c.moving)
        testing.expectf(t,got==c.interval,"%s: %d, not %d",c.name,got,c.interval)
    }
}
