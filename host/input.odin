package host

import "core:sync"
import "mirai:core"
import "mirai:platform"
import render "mirai:render"

// Network clocks keep running while a local view loads.
@(private)
local_clock :: proc(w:core.World_Ref) -> bool {
    network:=core.world_storage_read_of(core.world_read(w),core.Network)
    return network.ptr==nil || network.role==.Standalone
}

// A root replacement, never a section, needs its content ready before the next
// tick, and a new view even if it kept the seats.
app_scene_replaced :: proc(app:^App,w:core.World_Ref) {
    if at:=world_slot_of(app,w.data);at>=0 {app.worlds[at].replaced=true}
    if input:=core.world_storage_of(w,core.Frame_Input);input!=nil && input.view_ready {
        input.view_ready=false
        input.awaiting_view=true
    }
}

// Only a completed scene draw proves which variants it needed. A later turn or
// streaming request must not take control away again.
@(private)
first_view_drawn :: proc(app:^App,drawn:bool,pending:int) {
    input:=first_view_input(app,drawn,pending)
    if opening:=app.opening;opening!=nil {
        if input==nil {opening.page_draw=0;return}
        // Like an automatic capture, never hold the picture indefinitely for refinement.
        if opening.page_wait<CAPTURE_LIGHT_MAX && (app.building>0 || render.renderer_pages_settling(app.renderer,&opening.page_draw)) {
            opening.page_wait+=1
            return
        }
    }
    if input!=nil {input.view_ready=true}
}

@(private="file")
first_view_input :: proc(app:^App,drawn:bool,pending:int) -> ^core.Frame_Input {
    if !drawn || app.ui_only || pending!=0 {return nil}
    // Until an arriving mesh is drawable, this frame cannot say which pipelines it needs.
    if pending_assets(app)!=0 || render.renderer_geometry_pending(app.renderer) {return nil}
    for load in app.shaders.loads {
        if load.ticket>app.shaders.published && !sync.atomic_load(&load.dropped) {return nil}
    }
    world:=app_world_of(app,app.first_view)
    if world==nil {return nil}
    input:=core.world_storage_of(app_world_ref(app,world),core.Frame_Input)
    return input if input!=nil && !input.preparing else nil
}

// Physical controller number for each local slot, one-based. Zero leaves it empty.
Gamepad_Sources :: [platform.GAMEPAD_CAPACITY]u8

input_from_platform :: proc "contextless" (
    tick:$T,blocked:=false,gamepads:^Gamepad_Sources=nil,discard_mouse:=false,
) -> (input:core.Input) where T==platform.Input_Tick || T==platform.Input_Frame {
    input.keys_down,input.keys_pressed,input.keys_released=tick.keys_down,tick.keys_pressed,tick.keys_released
    input.mouse_position=tick.mouse_position
    if discard_mouse {
        input.pressure=1
    } else {
        input.mouse_down,input.mouse_pressed,input.mouse_released=tick.mouse_down,tick.mouse_pressed,tick.mouse_released
        input.mouse_delta,input.wheel=tick.mouse_delta,tick.wheel
        input.pressure,input.eraser=tick.pressure,tick.eraser
    }
    when T==platform.Input_Frame {input.window_size={f32(tick.window.size.x),f32(tick.window.size.y)}}
    else {input.window_size=tick.window_size}
    if blocked {input={mouse_position=tick.mouse_position,pressure=1}}
    if gamepads!=nil {
        for source,slot in gamepads^ {
            if source==0 || int(source)>len(tick.gamepads) {continue}
            input.gamepads[slot]=tick.gamepads[source-1]
            if tick.device.gamepad && tick.device.slot==source-1 {
                input.device={gamepad=true,slot=u8(slot)}
            }
        }
    } else if !blocked {input.gamepads,input.device=tick.gamepads,tick.device}
    return
}
