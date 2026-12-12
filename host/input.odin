package host

import "core:sync"
import "mirai:core"
import "mirai:platform"

// Network clocks keep running while a local view loads.
@(private)
local_clock :: proc(w:core.World_Ref) -> bool {
    network:=core.world_storage_read_of(core.world_read(w),core.Network)
    return network.ptr==nil || network.role==.Standalone
}

// A root replacement, never a section, needs a new view even if it kept the seats.
app_scene_replaced :: proc(w:core.World_Ref) {
    if input:=core.world_storage_of(w,core.Frame_Input);input!=nil && input.view_ready {
        input.view_ready=false
        input.awaiting_view=true
    }
}

// Only a completed scene draw proves which variants it needed. A later turn or
// streaming request must not take control away again.
@(private)
first_view_drawn :: proc(app:^App,drawn:bool,pending:int) {
    if !drawn || app.ui_only || pending!=0 {return}
    // Until an arriving mesh is drawable, this frame cannot say which pipelines it needs.
    if pending_assets(app)!=0 {return}
    for load in app.shaders.loads {
        if load.ticket>app.shaders.published && !sync.atomic_load(&load.dropped) {return}
    }
    world:=app_world_of(app,app.first_view)
    if world==nil {return}
    if input:=core.world_storage_of(app_world_ref(app,world),core.Frame_Input);input!=nil && !input.preparing {
        input.view_ready=true
    }
}

// Physical controller number for each local slot, one-based. Zero leaves it empty.
Gamepad_Sources :: [platform.GAMEPAD_CAPACITY]u8

input_from_platform :: proc "contextless" (tick:$T,blocked:=false,gamepads:^Gamepad_Sources=nil) -> (input:core.Input) where T==platform.Input_Tick || T==platform.Input_Frame {
    input.keys_down,input.keys_pressed,input.keys_released=tick.keys_down,tick.keys_pressed,tick.keys_released
    input.mouse_down,input.mouse_pressed,input.mouse_released=tick.mouse_down,tick.mouse_pressed,tick.mouse_released
    input.mouse_position,input.mouse_delta=tick.mouse_position,tick.mouse_delta
    input.wheel=tick.wheel
    input.pressure,input.eraser=tick.pressure,tick.eraser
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
