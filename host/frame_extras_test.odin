package host

import "core:testing"
import "mirai:render"

@(test)
a_frame_keeps_every_instance_libraries_add_past_the_room_it_reserves :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator}
    defer extras_free(&app.extras)
    count:=FRAME_INSTANCE_RESERVE*4+1
    for i in 0..<count {
        testing.expect(t,extras_instance_add(&app.extras,render.Instance_Desc{object_id=u64(i)+1}),"no instance is refused")
    }
    instances:=extras_instances(&app.extras)
    testing.expect_value(t,len(instances),count)
    testing.expect_value(t,instances[count-1].object_id,u64(count))
    testing.expect_value(t,app.extras.dropped,0)
}

@(test)
window_and_capture_frames_keep_texture_views_after_scene_views_for_one_frame :: proc(t:^testing.T) {
    app:App
    views:Frame_Views
    for counts in ([][2]int{{0,1},{1,2},{len(app.views),TEXTURE_VIEW_CAPACITY},{0,0}}) {
        app.view_count=counts.x
        for i in 0..<counts.y {
            testing.expect(t,extras_texture_view_add(&app.extras,{texture=render.Texture_Handle(i+1)}))
        }
        frame:=frame_views(&app,&views)
        if !testing.expect_value(t,len(frame),counts.x+counts.y) {return}
        for view,i in frame {
            testing.expect_value(t,view.texture,render.Texture_Handle(max(0,i-counts.x+1)))
        }
        frame_reset(&app)
        testing.expect_value(t,len(frame_views(&app,&views)),0)
    }
}
