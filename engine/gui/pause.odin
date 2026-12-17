package gui

import "core:slice"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import "mirai:platform"

// What the screens ask of the game and the window: the Menu action, the clock
// and the mouse. A game writes none of it: a screen says Modal and pause, and
// the mouse is the game's while the seat with it drives a body the mouse
// turns and no Modal is up. A cursor that stays free needs a seat that drives
// nothing, a look not bound to the mouse or blocked, or a Modal screen.

// The menu of the game: what opens and closes it (menu_pressed).
@(actions)
Menu_Action :: enum u8 {Menu}

// The bindings of the menu action when Input_Settings does not name it.
menu_action_defaults :: proc "contextless" () -> [Menu_Action]inp.Action_Bindings {
    return {.Menu=inp.button_in(inp.CONTEXT_ALWAYS,.Escape,.Start)}
}

// Whether a screen stops the clock this frame.
screen_pauses :: proc "contextless" (screen:UI_Screen,hiding:bool) -> bool {
    return screen.pause && screen.input==.Modal && !hiding
}

@(private)
menu_report :: proc(gui:^Gui,pressed:bool) {
    if pressed && !gui.escape_used {append(&gui.pending,UI_Event{entity=core.NONE,kind=.Menu,item=-1,from_item=-1})}
}

// The clock is held while a pause screen shows, and given back when none
// does. A network session does not stop it, and the clock the game itself
// stopped is not the screen's to give back.
@(private)
clock_apply :: proc(gui:^Gui,paused:bool,requests:^core.Clock_Requests,role:core.Network_Role) {
    wanted:=gui.pausing && role==.Standalone
    if wanted==gui.clock_held || wanted && paused {return}
    gui.clock_held=wanted
    if wanted {
        core.pause(requests)
    } else if role!=.Client {
        core.resume(requests)
    }
}

// Whether the game should hold the mouse.
mouse_wanted :: proc(seats:^core.Table(inp.Seat,.Read),state:^inp.Seats,runtime:core.Ref(inp.Seat_States),bindings:^inp.Input_Map,look:inp.Action,modal:bool) -> bool {
    if modal || !inp.action_reads_mouse(bindings,look) {return false}
    seat:=inp.focused(core.ref(state),seats)
    if source:=inp.seat_runtime(runtime,seat);source!=nil && source.blocked&inp.action_bit(look)!=0 {return false}
    return inp.body_of(seats,seat)!=core.NONE
}

@(private)
release_key_free :: proc(bindings:^inp.Input_Map) -> bool {
    for &action,i in bindings.actions {
        if bindings.declared&inp.action_bit(inp.Action(i))==0 {continue}
        for &binding in inp.action_bindings(&action) {
            if slice.contains(binding.inputs[:],.F1) || slice.contains(binding.chord[:],.F1) {return false}
        }
    }
    return true
}

// After the screens have ended: what they ask of the game and the window.
// The mouse waits while the editor has it, or for a world the window does not see.
@(step="ui",stage="end",after="gui_frame_end")
gui_window_apply :: proc(
    gui:^Gui,app:^host.App,menu:inp.Frame_Input_Of(Menu_Action),look:inp.Frame_Input_Of(inp.Look_Action),seats:^core.Table(inp.Seat,.Read),state:core.Ref(inp.Seats),runtime:core.Ref(inp.Seat_States),bindings:core.Ref(inp.Input_Map),
    clock:core.Ref(core.Clock),clock_requests:^core.Clock_Requests,network:core.Ref(core.Network),
) {
    if gui==nil {return}
    // The menu of the focused slot past the blocks: those of its own screens take it from the game.
    menu_report(gui,inp.action(&menu.actions.ptr.slots[clamp(state.focus,0,inp.LOCAL_CAPACITY-1)],inp.action_of(menu,.Menu)).pressed)
    clock_apply(gui,clock.paused,clock_requests,network.role)
    if app.platform==nil || app.renderer==nil || app.game_input_blocked || app.game_mouse_off {return}
    wanted:=mouse_wanted(seats,state.ptr,runtime,bindings.ptr,inp.action_of(look,.Look),gui.modal_up)
    toggle:=app.world!=nil && .F1 in platform.input_frame(app.platform).keys_pressed &&
            release_key_free(bindings.ptr)
    host.app_mouse_capture(app,wanted,toggle)
}
