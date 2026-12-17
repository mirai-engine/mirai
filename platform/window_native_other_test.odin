#+build !windows
package platform

import "core:testing"
import sdl "vendor:sdl3"

// AppKit needs the process main thread. The inline test runner stays on it.
native_hidden_window_checks :: proc(t:^testing.T) {
    if ODIN_OS!=.Darwin || !testing.INLINE {return}
    p,error:=create({video_driver="cocoa",window={title="Mirai hidden test",hidden=true,no_surface=true},pacing=Frame_Pacing{}})
    testing.expect_value(t,error,Error.None)
    if p==nil {return}
    defer destroy(p)
    testing.expect_value(t,string(sdl.GetCurrentVideoDriver()),"cocoa")
    testing.expect(t,!sdl.GetHintBoolean(sdl.HINT_MAC_PRESS_AND_HOLD,true))
    testing.expect(t,!input_frame(p).window.focused && !input_frame(p).window.visible)
    window_set_relative_mouse(p,true)
    testing.expect(t,window_relative_mouse(p) && !sdl.TextInputActive(p.window.handle))
    window_set_relative_mouse(p,false)
    testing.expect(t,!window_relative_mouse(p) && sdl.TextInputActive(p.window.handle))
}
native_veiled_window_checks :: proc(t:^testing.T) {}
