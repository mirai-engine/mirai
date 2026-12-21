package metalfx

import "core:testing"
import render "mirai:engine/render"

// The content scales a scaler is made with: output over the allocated input
// at the least, over the least share a frame draws at the most, within what
// the system takes; a frame drawn larger than it is shown has none.
@(test)
the_scaler_is_made_for_every_share_the_view_may_draw :: proc(t: ^testing.T) {
	Case :: struct {
		name:              string,
		frame:             Metalfx_Frame,
		smin, smax:        f32,
		least, most:       f32,
		ok:                bool,
	}
	cases := []Case {
		{"all drawn at 1:2", {input = {960, 540}, output = {1920, 1080}, content_min = 1}, 0, 0, 2, 2, true},
		{"dynamic down to 0.6", {input = {1280, 720}, output = {1920, 1080}, content_min = 0.6}, 0, 0, 1.5, 2.5, true},
		{"native size", {input = {1920, 1080}, output = {1920, 1080}, content_min = 1}, 0, 0, 1, 1, true},
		{"static view below minimum", {input = {1920, 1080}, output = {1920, 1080}, content_min = 1}, 1.2, 0, 0, 0, false},
		{"dynamic view partly below minimum", {input = {1920, 1080}, output = {1920, 1080}, content_min = 0.5}, 1.2, 2, 1.2, 2, true},
		{"the system takes no more", {input = {1280, 720}, output = {1920, 1080}, content_min = 0.5}, 1, 2, 1.5, 2, true},
		{"past what the system takes", {input = {640, 360}, output = {1920, 1080}, content_min = 1}, 1, 2, 0, 0, false},
		{"drawn larger than shown", {input = {2560, 1440}, output = {1920, 1080}, content_min = 1}, 0, 0, 0, 0, false},
		{"no output", {input = {1280, 720}, content_min = 1}, 0, 0, 0, 0, false},
		{"invalid share", {input = {1920, 1080}, output = {1920, 1080}, content_min = 0}, 0, 0, 0, 0, false},
		{"integer rounding", {input = {1278, 717}, output = {1917, 1076}, content_min = 0.6}, 0, 0, 1.5, 1076.0 / 430, true},
	}
	for c in cases {
		least, most, ok := metalfx_content_scales(c.frame, c.smin, c.smax)
		testing.expectf(t, ok == c.ok, "%s: ok %v", c.name, ok)
		if !c.ok || !ok {continue}
		testing.expectf(t, abs(least - c.least) < 1e-4 && abs(most - c.most) < 1e-3, "%s: %v to %v", c.name, least, most)
	}
}

// A scaler serves the frames of the sizes it was made for and of no smaller
// share drawn; any other is made again.
@(test)
a_scaler_serves_only_the_sizes_it_was_made_for :: proc(t: ^testing.T) {
	made := Metalfx_Scaler{handle = rawptr(uintptr(1)), input = {1280, 720}, output = {1920, 1080}, content_min = 0.6}
	Case :: struct {
		name:   string,
		scaler: Metalfx_Scaler,
		frame:  Metalfx_Frame,
		fits:   bool,
	}
	cases := []Case {
		{"same sizes", made, {input = {1280, 720}, output = {1920, 1080}, content_min = 0.6}, true},
		{"a larger least share", made, {input = {1280, 720}, output = {1920, 1080}, content_min = 1}, true},
		{"a smaller least share", made, {input = {1280, 720}, output = {1920, 1080}, content_min = 0.5}, false},
		{"another input", made, {input = {960, 540}, output = {1920, 1080}, content_min = 0.6}, false},
		{"another output", made, {input = {1280, 720}, output = {2560, 1440}, content_min = 0.6}, false},
		{"none made", {}, {}, false},
	}
	for c in cases {
		testing.expectf(t, metalfx_fits(c.scaler, c.frame) == c.fits, "%s", c.name)
	}
}

@(test)
the_metalfx_pipeline_replaces_only_the_resolve :: proc(t: ^testing.T) {
    state: Metalfx_Runtime
    pass := metalfx_pass(&state)
    renderer := new(render.Renderer)
    defer free(renderer)
    handle, problem := render.resolve(renderer, {passes = {pass}})
    testing.expect(t, handle != 0 && renderer.main_pipeline == handle, problem)
    testing.expect(t, pass.stage == .Custom && pass.record == metalfx_record && pass.user == &state)
    reads, writes: bit_set[render.Render_Resource]
    for use in pass.uses {
        if use.access == .Write {writes += {use.resource}} else {reads += {use.resource}}
    }
    testing.expect(t, reads == {.Display, .Depth, .Motion, .Reactive})
    testing.expect(t, writes == {.Taa})
}

@(test)
a_scaler_uses_only_content_in_its_supported_range :: proc(t: ^testing.T) {
    scaler := Metalfx_Scaler{input = {1280, 720}, output = {1920, 1080}, least = 1.5, most = 2}
    Case :: struct {size: [2]u32, accepted: bool}
    for c in ([]Case{
        {{1280, 720}, true}, {{960, 540}, true}, {{959, 540}, false}, {{960, 539}, false},
        {{1281, 720}, false}, {{1280, 721}, false}, {{0, 720}, false}, {{1280, 0}, false},
    }) {
        testing.expectf(t, metalfx_accepts(scaler, {content = c.size}) == c.accepted, "%v", c.size)
    }
}

@(test)
metalfx_history_requires_a_successful_previous_frame_of_this_view :: proc(t: ^testing.T) {
    state: Metalfx_Runtime
    state.views[0] = {next_frame = 8, encoded = true, light_scale = 1}
    state.views[1] = {next_frame = 8, encoded = false}
    s := render.Pass{
        frame = 8, history = true, light_scale = 1, width = 960, height = 540, target_width = 1280, target_height = 720,
        output_width = 1920, output_height = 1080, target_scale_min = 0.75, jitter = {-0.25, 0.125},
    }
    frame := metalfx_frame(&s, &state.views[0])
    testing.expect(t, !frame.reset && frame.content == {960, 540} && frame.input == {1280, 720})
    testing.expect(t, frame.motion_scale == {960, 540} && frame.jitter == {-0.25, 0.125})
    testing.expect(t, metalfx_frame(&s, &state.views[1]).reset, "previous encode failed")
    s.light_scale = 1.0 / 64
    testing.expect(t, metalfx_frame(&s, &state.views[0]).reset, "new light units")
    s.light_scale = 1
    s.history = false
    testing.expect(t, metalfx_frame(&s, &state.views[0]).reset, "cut or reordered view")
    s.history, s.frame = true, 9
    testing.expect(t, metalfx_frame(&s, &state.views[0]).reset, "skipped frame")
    metalfx_collect(&state, 8 + render.MAX_FRAMES_IN_FLIGHT - 1)
    testing.expect(t, state.views[0].encoded, "still in flight")
    metalfx_collect(&state, 8 + render.MAX_FRAMES_IN_FLIGHT)
    testing.expect(t, !state.views[0].encoded && state.views[1].next_frame == 0)
}
