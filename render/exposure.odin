package mirai_render

import "core:math"
import "mirai:rhi"
import "mirai:render/abi"

// The exposure of each view (Camera.exposure). Before the tonemap of a view,
// exposure_histogram.comp counts the light of its image and
// exposure_adapt.comp turns the counts into the exposure value the tonemap
// reads, on the GPU, in the same frame. The passes of the next frame take it
// from there (Gpu_Frame.exposure, frame_exposure_copy); a copy for the CPU
// gives them one when they cannot.

// EXPOSURE_BINS of exposure.slang; the histogram has one more count, of the pixels of sky.
EXPOSURE_BINS :: abi.EXPOSURE_BINS

// About how many pixels the meter reads, on a grid over the image whatever its size.
EXPOSURE_SAMPLES :: 65536

// Exposure_State of exposure.slang.
Gpu_Exposure :: struct {
	ev100:      f32,
	exposure:   f32, // the scene-linear value of one render unit
	source:     u32, // 0 before the first image, abi.EXPOSURE_ESTIMATED or abi.EXPOSURE_METERED
	generation: u32, // View_State.exposure_generation it was adapted in
	target:     f32, // EV100 ev100 comes to: what its frame metered
}
#assert(size_of(Gpu_Exposure) == 20)

// EV100 within which an auto exposure has come to what it meters: a quarter
// of a stop, which the eye barely tells.
EXPOSURE_SETTLED :: f32(0.25)

// What the last exposure pass of a view was recorded with: the exposure it
// leaves in view.exposure is that of the next frame while these hold.
Exposure_Adapted :: struct {
	generation:   u32,
	compensation: f32,
	light_scale:  f32,
	recorded:     bool,
}

@(private)
view_exposure_buffers :: proc(r: ^Renderer, cmd: ^rhi.Command_List, view: ^View_State) -> bool {
	if view.exposure != 0 {return true}
	d := r.device
	view.exposure = rhi.buffer_create(d, {size = size_of(Gpu_Exposure), usage = {.Storage, .Transfer_Src}, name = "exposure"})
	view.exposure_histogram = rhi.buffer_create(d, {size = (EXPOSURE_BINS + 1) * 4, usage = {.Storage}, name = "exposure histogram"})
	for &b in view.exposure_readback {b = rhi.buffer_create(d, {size = size_of(Gpu_Exposure), memory = .Readback, name = "exposure readback"})}
	made := view.exposure != 0 && view.exposure_histogram != 0
	for b in view.exposure_readback {made &&= b != 0}
	if !made {
		set_error(r, "exposure: %s", rhi.device_error(d))
		view_exposure_release(r, view)
		return false
	}
	rhi.cmd_fill_buffer(cmd, view.exposure, 0, size_of(Gpu_Exposure), 0)
	rhi.cmd_fill_buffer(cmd, view.exposure_histogram, 0, (EXPOSURE_BINS + 1) * 4, 0)
	for b in view.exposure_readback {
		if mapped := rhi.buffer_mapped(d, b); mapped != nil {(cast(^Gpu_Exposure)mapped)^ = {}}
	}
	view.ev100_known, view.exposure_adapted, view.exposure_settling = false, {}, true
	return true
}

// The EV100 a view with nothing to meter yet begins at (exposure_first of
// exposure.slang): a middle gray card under the strongest light, which the
// light scale brings near one.
exposure_first :: proc "contextless" (light_scale: f32, range: [2]f32) -> f32 {
	return clamp(math.log2(MIDDLE_GRAY / light_scale * 100 / LIGHT_METER_K), range[0], range[1])
}

// The exposure the CPU writes in Gpu_Frame.exposure for the passes of the
// view: that of the camera when it is manual, else the one a frame before read
// back. Until one of its present generation comes back (after a cut the GPU
// takes the metered one at once), the last one it knew, or with none where the
// view begins.
@(private)
view_exposure :: proc(p: ^Pass) -> f32 {
	view := p.view
	if b := view.exposure_readback[p.slot]; b != 0 {
		if mapped := rhi.buffer_mapped(p.r.device, b); mapped != nil {
			state := (cast(^Gpu_Exposure)mapped)^
			if state.source != 0 && state.generation == view.exposure_generation {
				view.ev100, view.ev100_known = state.ev100, true
				view.exposure_settling = abs(state.target - state.ev100) > EXPOSURE_SETTLED
			}
		}
	}
	e := exposure_of_camera(p.r, p.camera)
	scale := p.r.scene.light_scale if p.r.scene.light_scale > 0 else 1
	ev100 := e.ev100
	if e.mode == .Auto {ev100 = view.ev100 if view.ev100_known else exposure_first(scale, e.range if e.range != {} else AUTO_EXPOSURE_RANGE)}
	if view == &p.r.main {
		p.r.stats.ev100 = ev100
		p.r.stats.view_ev100[0] = ev100
		p.r.stats.view_ev100_count = max(p.r.stats.view_ev100_count, 1)
		p.r.stats.exposure_settling = e.mode == .Auto && view.exposure_settling
	} else if !p.texture && p.r.view_count > 0 && p.index >= 0 && p.index < p.r.view_count && view == &p.r.views[p.index] {
		p.r.stats.view_ev100[p.index] = ev100
		p.r.stats.view_ev100_count = max(p.r.stats.view_ev100_count, p.index + 1)
		if p.index == 0 {
			p.r.stats.ev100 = ev100
			p.r.stats.exposure_settling = e.mode == .Auto && view.exposure_settling
		} else {
			p.r.stats.exposure_settling ||= e.mode == .Auto && view.exposure_settling
		}
	}
	return exposure_of_ev100(ev100 - e.compensation) / scale
}

// Per-view EV100 before compensation for window view `index`, or false when out of range.
renderer_view_ev100 :: proc "contextless" (r: ^Renderer, index := 0) -> (ev100: f32, ok: bool) {
	if r == nil || index < 0 || index >= r.stats.view_ev100_count {return 0, false}
	return r.stats.view_ev100[index], true
}

// Refreshes per-view exposure stats from readback slot once the GPU is idle.
@(private)
read_exposure_stats :: proc(r: ^Renderer, slot: int) {
	read_view :: proc(r: ^Renderer, view: ^View_State, slot: int) -> (ev100: f32, settling: bool, ok: bool) {
		b := view.exposure_readback[slot]
		if b == 0 {return}
		mapped := rhi.buffer_mapped(r.device, b)
		if mapped == nil {return}
		state := (cast(^Gpu_Exposure)mapped)^
		if state.source == 0 || state.generation != view.exposure_generation {return}
		view.ev100, view.ev100_known = state.ev100, true
		view.exposure_settling = abs(state.target - state.ev100) > EXPOSURE_SETTLED
		return state.ev100, view.exposure_settling, true
	}
	if r.view_count > 0 {
		settling := false
		for i in 0 ..< r.view_count {
			if ev100, s, ok := read_view(r, &r.views[i], slot); ok {
				r.stats.view_ev100[i] = ev100
				r.stats.view_ev100_count = max(r.stats.view_ev100_count, i + 1)
				if i == 0 {r.stats.ev100 = ev100}
				settling ||= s
			}
		}
		if r.stats.view_ev100_count > 0 {r.stats.exposure_settling = settling}
	} else if ev100, s, ok := read_view(r, &r.main, slot); ok {
		r.stats.ev100 = ev100
		r.stats.view_ev100[0] = ev100
		r.stats.view_ev100_count = max(r.stats.view_ev100_count, 1)
		r.stats.exposure_settling = s
	}
}

// Whether auto exposure snaps instantaneously to the metered target in this pass:
// on frame 0 of a view, on the first pass of a new exposure_generation (camera cut
// or world switch), or while GI probes are still warming up from cold start.
@(private)
exposure_should_snap :: proc "contextless" (r: ^Renderer, view: ^View_State) -> bool {
	if view.turn == 0 || !view.exposure_adapted.recorded || view.exposure_adapted.generation != view.exposure_generation {
		return true
	}
	if r.settings.gi_enabled && (!r.ddgi.valid || r.ddgi.needs_clear != .None || r.gi_warm || r.gi_warm_spread > 0) {
		return true
	}
	return false
}

// Whether the auto exposure of the main view is still coming to what it
// meters, as the frames read back: a capture that waits for it draws on.
renderer_exposure_settling :: proc "contextless" (r: ^Renderer) -> bool {return r != nil && r.stats.exposure_settling}

// How a view exposes: as its camera, when the camera has an exposure of its
// own, or else as the scene.
@(private)
exposure_of_camera :: proc(r: ^Renderer, camera: Camera) -> Exposure {return camera.exposure if camera.exposure.own else r.scene.exposure}

// Over the exposure the CPU wrote in the constants of a view, the one the GPU
// left for it in its last frame, when that frame adapted it with the
// generation, compensation and light scale of this one: the passes follow an
// auto exposure a frame behind the tonemap. A manual one, and the first frame
// after a discontinuity, keep the CPU's.
@(private)
frame_exposure_copy :: proc(p: ^Pass, constants: rhi.Transient) {
	view := p.view
	e := exposure_of_camera(p.r, p.camera)
	if e.mode != .Auto || view.exposure == 0 || constants.ptr == nil {return}
	scale := p.r.scene.light_scale if p.r.scene.light_scale > 0 else 1
	if view.exposure_adapted != (Exposure_Adapted{generation = view.exposure_generation, compensation = e.compensation, light_scale = scale, recorded = true}) {return}
	rhi.cmd_copy_buffer(p.cmd, view.exposure, u64(offset_of(Gpu_Exposure, exposure)), constants.buffer, constants.offset + u64(offset_of(Gpu_Frame, exposure)), size_of(f32))
}

// The exposure of the views whose camera has none of its own; zero: Auto at once.
scene_set_exposure :: proc(r: ^Renderer, e: Exposure) {r.scene.exposure = e}

// The display transform of every view of the scene; zero: PBR Neutral.
// Previews, thumbnails and the UI studio keep PBR Neutral.
scene_set_display :: proc(r: ^Renderer, d: Display_Transform) {r.scene.display = d}

// Meters the light of the image before its temporal resolve (auto) into the
// histogram of the view, at the end of the last stage that draws into it
// (exposure_meter_stage), while the surfaces of the G-buffer are at hand.
@(private)
exposure_meter :: proc(p: ^Pass) -> bool {
	r, cmd, view := p.r, p.cmd, p.view
	e := exposure_of_camera(r, p.camera)
	scale := r.scene.light_scale if r.scene.light_scale > 0 else 1
	if e.mode == .Auto {
		rhi.cmd_timestamp(cmd, "exposure meter")
		t := p.t
		Meter :: struct {light_scale, step: f32, grid: [2]u32}
		step := max(math.sqrt(f32(t.width) * f32(t.height) / EXPOSURE_SAMPLES), 1)
		meter := Meter{light_scale = scale, step = step, grid = {u32(math.ceil(f32(t.width) / step)), u32(math.ceil(f32(t.height) / step))}}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Exposure_Histogram])
		set_params(cmd, &meter)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.display)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.albedo)
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.emission)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.normal)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, view.exposure_histogram)
		rhi.cmd_dispatch(cmd, groups(meter.grid.x, 16), groups(meter.grid.y, 16))
	}
	return true
}

// Of the stages of a plan, the last that draws into the image before its
// temporal resolve: where the exposure meters it.
@(private)
exposure_meter_stage :: proc "contextless" (plan: ^Render_Plan) -> Render_Stage {
	if .Transparency in plan.stages {return .Transparency}
	if .Lit in plan.stages {return .Lit}
	return .Composite
}

// Leaves the exposure of this frame in view.exposure, from what
// exposure_meter counted, with a copy for the CPU.
@(private)
pass_exposure :: proc(p: ^Pass) -> bool {
	r, cmd, view := p.r, p.cmd, p.view
	e := exposure_of_camera(r, p.camera)
	scale := r.scene.light_scale if r.scene.light_scale > 0 else 1
	rhi.cmd_timestamp(cmd, "exposure")
	Adapt :: struct {manual: u32, ev100, compensation, adaptation: f32, range: [2]f32, dt, light_scale: f32, generation, speed: u32, pad: [2]u32, sky_through: [4]f32}
	adaptation := f32(0) if exposure_should_snap(r, view) else max(e.adaptation, 0)
	adapt := Adapt{manual = 1 if e.mode == .Manual else 0, ev100 = e.ev100, compensation = e.compensation, adaptation = adaptation, range = e.range if e.range != {} else AUTO_EXPOSURE_RANGE, dt = r.delta_time, light_scale = scale, generation = view.exposure_generation, speed = 1 if e.adaptation_mode == .Speed else 0, sky_through = 1}
	// A view drawn from the eye of the frame in a medium (frame_eye_medium): what of the sky reaches it.
	if p.camera.position == r.frame_eye {for c, i in r.eye_taken {adapt.sky_through[i] = math.exp(-c)}}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Exposure_Adapt])
	set_params(cmd, &adapt)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, view.exposure_histogram)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, view.exposure)
	rhi.cmd_dispatch(cmd, 1)
	view.exposure_adapted = {generation = view.exposure_generation, compensation = e.compensation, light_scale = scale, recorded = true}
	rhi.cmd_copy_buffer(cmd, view.exposure, 0, view.exposure_readback[p.slot], 0, size_of(Gpu_Exposure))
	rhi.cmd_barrier_buffer(cmd, view.exposure_readback[p.slot], .Host_Read)
	return true
}
