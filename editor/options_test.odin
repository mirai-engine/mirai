package editor

import "core:testing"

// A headless editor draws its UI at the density asked for, which a restart keeps; a window takes the one of its display.
@(test)
a_headless_editor_takes_the_density_of_its_ui :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--density","1.25"})
    testing.expect(t,ok)
    testing.expect_value(t,o.density,f32(1.25))
    kept:=options_passed({"--headless","--density","1.5","--frames","3"})
    testing.expect_value(t,len(kept),3)
    if len(kept)==3 {testing.expect_value(t,kept[2],"1.5")}
    _,ok=options_read({"--density","1.25"})
    testing.expect(t,!ok,"a window takes the density of its display")
    _,ok=options_read({"--headless","--density","9"})
    testing.expect(t,!ok)
    _,ok=options_read({"--headless","--density","high"})
    testing.expect(t,!ok)
}

// --native-resolution draws a headless editor at the lines its views span, which a restart keeps;
// a window takes what its settings say.
@(test)
a_headless_editor_draws_at_native_resolution_when_asked :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--native-resolution"})
    testing.expect(t,ok && o.native_resolution)
    o,ok=options_read({"--headless"})
    testing.expect(t,ok && !o.native_resolution)
    _,ok=options_read({"--native-resolution"})
    testing.expect(t,!ok,"a window draws at the resolution of its settings")
    kept:=options_passed({"--headless","--native-resolution","--frames","3"})
    testing.expect_value(t,len(kept),2)
    if len(kept)==2 {testing.expect_value(t,kept[1],"--native-resolution")}
}

// --api-port 0 asks for a free port, never the default one, which stays the one of the user's editor.
@(test)
api_port_zero_is_a_free_one_and_never_the_default :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--api-port","0"})
    testing.expect(t,ok && o.api_port_any && o.api_port==0)
    o,ok=options_read({"--api-port","7957"})
    testing.expect(t,ok && !o.api_port_any && o.api_port==7957)
    o,ok=options_read({})
    testing.expect(t,ok && !o.api_port_any && o.api_port==0,"without it: the default one")
    _,ok=options_read({"--api-port","-1"})
    testing.expect(t,!ok)
    _,ok=options_read({"--api-port","70000"})
    testing.expect(t,!ok)
}

// --gpu-turn names the handle of the turn of the GPU the tool gave; a restart
// passes the one the editor holds (gpu_turn_pass), never the one it was given.
@(test)
the_turn_of_the_gpu_is_a_handle_and_a_restart_passes_its_own :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--gpu-turn","1234"})
    testing.expect(t,ok && o.gpu_turn==1234)
    _,ok=options_read({"--gpu-turn","0"})
    testing.expect(t,!ok)
    _,ok=options_read({"--gpu-turn","many"})
    testing.expect(t,!ok)
    testing.expect_value(t,len(options_passed({"--headless","--gpu-turn","1234"})),1)
}
