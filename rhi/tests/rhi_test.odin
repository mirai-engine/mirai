package rhi_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:math"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import "core:thread"
import "mirai:rhi"
import "mirai:rhi/shared_device"

@(private = "file")
test_device :: proc(t: ^testing.T) -> ^rhi.Device {
	return shared_device.create_or_skip(t, {on_message = rhi.message_print, app_name = "mirai rhi tests", validation = true, allow_hardware_ray_tracing = true, upload_bytes_per_frame = 1 << 20})
}

@(private = "file")
expect_clean :: proc(t: ^testing.T, d: ^rhi.Device) {
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(d), rhi.device_validation_message(d))
}

// A fill sets bytes on every backend: a value of 1 in a word of a dispatch
// would be 0x01010101 groups.
@(test)
rhi_fill_buffer_sets_every_byte_of_its_range_only :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	buffer := rhi.buffer_create(d, {size = 16, usage = {.Storage}, memory = .GPU, name = "fill"})
	testing.expect(t, buffer != 0, rhi.device_error(d))
	words := [4]u32{1, 2, 3, 4}
	testing.expect(t, rhi.buffer_upload_slice(d, buffer, 0, words[:]), rhi.device_error(d))
	cmd, ok := rhi.frame_begin(d)
	testing.expect(t, ok, rhi.device_error(d))
	if !ok {return}
	rhi.cmd_fill_buffer(cmd, buffer, 4, 8, 0xAB)
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	rhi.device_wait_idle(d)
	echo: [4]u32
	testing.expect(t, rhi.buffer_read_slice(d, buffer, 0, echo[:]), rhi.device_error(d))
	testing.expect_value(t, echo, [4]u32{1, 0xABABABAB, 0xABABABAB, 4})
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

// A loss stops every submission and wait at once, keeps its first cause with
// where the GPU stopped (the labels left open and the pipeline bound, by the
// name it was made with even after that text went), and the device is still
// destroyed cleanly.
@(test)
rhi_a_lost_device_fails_every_submission_and_wait_at_once :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	buffer := rhi.buffer_create(d, {size = 16, usage = {.Storage}, memory = .GPU, name = "lost"})
	testing.expect(t, buffer != 0, rhi.device_error(d))
	name := [?]u8{'f', 'i', 'l', 'l', ' ', 'L', 'a', 'v', 'a'}
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = string(name[:])})
	testing.expect(t, pipeline != 0, rhi.device_error(d))
	name = {}
	cmd, ok := rhi.frame_begin(d)
	testing.expect(t, ok, rhi.device_error(d))
	if !ok {return}
	rhi.cmd_push_label(cmd, "A")
	rhi.cmd_fill_buffer(cmd, buffer, 0, 16, 1)
	rhi.cmd_pop_label(cmd)
	rhi.cmd_push_label(cmd, "B")
	rhi.cmd_bind_pipeline(cmd, pipeline)
	rhi.cmd_fill_buffer(cmd, buffer, 0, 16, 2)
	rhi.device_lose(d)
	testing.expect(t, !rhi.frame_end(d, cmd), "the submission of the frame reports the loss")
	failure, text := rhi.device_failure(d)
	testing.expect_value(t, failure, rhi.Device_Failure.Lost)
	testing.expectf(t, strings.has_prefix(text, "vkQueueSubmit2 reported the GPU device lost") || strings.has_prefix(text, "the frame command buffer failed: the GPU device was lost"), "the cause names the call that found it: %s", text)
	testing.expectf(t, strings.has_suffix(text, "(provoked by device_lose)"), "the cause says it was provoked: %s", text)
	if rhi.device_info(d).features.stop_place {
		testing.expectf(t, strings.contains(text, "stopped in B") && !strings.contains(text, "A > B"), "the cause names the label left open, not the one closed: %s", text)
		when rhi.SHADER_FORMAT == .Spirv {testing.expectf(t, strings.contains(text, "pipeline fill Lava"), "and the pipeline bound: %s", text)}
	}
	started := time.tick_now()
	_, began := rhi.frame_begin(d)
	testing.expect(t, !began, "no frame begins on a lost device")
	testing.expect(t, !rhi.device_wait_idle(d), "waiting for a lost device fails")
	words := [4]u32{1, 2, 3, 4}
	testing.expect(t, !rhi.buffer_upload_slice(d, buffer, 0, words[:]), "an upload through an immediate list fails")
	echo: [4]u32
	testing.expect(t, !rhi.buffer_read_slice(d, buffer, 0, echo[:]), "a readback fails")
	testing.expect(t, time.tick_since(started) < time.Second, "nothing waits for the GPU")
	rhi.device_lose(d)
	_, again := rhi.device_failure(d)
	testing.expect_value(t, again, text)
	rhi.pipeline_destroy(d, pipeline)
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

// A loss of an immediate list comes from its submission too.
@(test)
rhi_a_lost_immediate_list_reports_the_loss :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	buffer := rhi.buffer_create(d, {size = 16, usage = {.Storage}, memory = .GPU, name = "lost"})
	words := [4]u32{1, 2, 3, 4}
	rhi.device_lose(d)
	testing.expect(t, !rhi.buffer_upload_slice(d, buffer, 0, words[:]), "the upload reports the loss")
	failure, _ := rhi.device_failure(d)
	testing.expect_value(t, failure, rhi.Device_Failure.Lost)
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

// A reset no call reports (device_lose without reported) is found by the
// frame that reads what its work left, which fails at once with the device
// lost instead of waiting for the GPU.
@(test)
rhi_a_reset_no_call_reports_fails_the_device_at_once :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	if !rhi.device_info(d).features.timestamps {
		fmt.println("skipped: the device has no timestamps")
		return
	}
	buffer := rhi.buffer_create(d, {size = 16, usage = {.Storage}, memory = .GPU, name = "reset"})
	testing.expect(t, buffer != 0, rhi.device_error(d))
	started := time.tick_now()
	began := true
	for frame in 0 ..= rhi.MAX_FRAMES_IN_FLIGHT {
		cmd: ^rhi.Command_List
		cmd, began = rhi.frame_begin(d)
		if !began {break}
		rhi.cmd_fill_buffer(cmd, buffer, 0, 16, u8(frame))
		if frame == 0 {rhi.device_lose(d, reported = false)}
		rhi.frame_end(d, cmd)
	}
	testing.expect(t, !began, "a frame after the reset does not begin")
	failure, text := rhi.device_failure(d)
	testing.expect_value(t, failure, rhi.Device_Failure.Lost)
	testing.expectf(t, strings.has_suffix(text, "(provoked by device_lose)"), "the cause says it was provoked: %s", text)
	testing.expect(t, time.tick_since(started) < time.Second, "nothing waits for the GPU")
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

@(test)
rhi_buffer_round_trip_and_compute :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	COUNT :: 1000
	input: [COUNT]f32
	for i in 0 ..< COUNT {input[i] = f32(i)}
	src := rhi.buffer_create(d, {size = size_of(input), usage = {.Storage}, memory = .GPU, name = "input"})
	dst := rhi.buffer_create(d, {size = size_of(input), usage = {.Storage}, memory = .GPU, name = "output"})
	testing.expect(t, src != 0 && dst != 0, rhi.device_error(d))
	testing.expect(t, rhi.buffer_upload_slice(d, src, 0, input[:]), rhi.device_error(d))
	echo: [COUNT]f32
	testing.expect(t, rhi.buffer_read_slice(d, src, 0, echo[:]), rhi.device_error(d))
	testing.expect_value(t, echo[999], f32(999))

	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = "fill"})
	testing.expect(t, pipeline != 0, rhi.device_error(d))
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	// Two frames: the second dispatch reads the first one's output, so the
	// tracker must insert a write-to-read barrier between them.
	for pass in 0 ..< 2 {
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok, rhi.device_error(d))
		if !ok {return}
		params := Params{count = COUNT, scale = 2, offset = 1}
		rhi.cmd_bind_pipeline(cmd, pipeline)
		rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
		rhi.cmd_bind_buffer(cmd, 1, src if pass == 0 else dst)
		rhi.cmd_bind_buffer(cmd, 2, dst if pass == 0 else src)
		rhi.cmd_dispatch(cmd, (COUNT + 63) / 64)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	}
	rhi.device_wait_idle(d)
	result: [COUNT]f32
	testing.expect(t, rhi.buffer_read_slice(d, src, 0, result[:]), rhi.device_error(d))
	for i in 0 ..< COUNT {
		expected := (f32(i) * 2 + 1) * 2 + 1
		if result[i] != expected {
			testing.expectf(t, false, "element %d: %f != %f", i, result[i], expected)
			break
		}
	}
	rhi.pipeline_destroy(d, pipeline)
	rhi.buffer_destroy(d, src)
	rhi.buffer_destroy(d, dst)
	expect_clean(t, d)
}

// Each dispatch owns a separate range of the same buffer. The next pass
// consumes every range with no intervening copy or timestamp.
@(test)
rhi_independent_dispatches_publish_all_ranges_to_the_next_pass :: proc(t: ^testing.T) {
	d := shared_device.create_or_skip(t, {
		app_name = "independent writes", upload_bytes_per_frame = 1 << 20,
	})
	if d == nil {return}
	defer rhi.device_destroy(d)
	WORDS :: 64
	PARTS :: 4
	COUNT :: WORDS * PARTS
	BYTES :: WORDS * size_of(f32)
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp")})
	if !testing.expect(t, pipeline != 0, rhi.device_error(d)) {return}
	defer rhi.pipeline_destroy(d, pipeline)
	buffers: [3]rhi.Buffer
	defer for b in buffers {rhi.buffer_destroy(d, b)}
	for &b in buffers {
		b = rhi.buffer_create(d, {size = COUNT * size_of(f32), usage = {.Storage}})
		if !testing.expect(t, b != 0, rhi.device_error(d)) {return}
	}
	input: [COUNT]f32
	for &v, i in input {v = f32(i)}
	uploaded := rhi.buffer_upload_slice(d, buffers[0], 0, input[:])
	if !testing.expect(t, uploaded, rhi.device_error(d)) {return}
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	for independent in ([2]bool{false, true}) {
		cmd, ok := rhi.frame_begin(d)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		rhi.cmd_fill_buffer(cmd, buffers[1], 0, COUNT * size_of(f32), 0)
		rhi.cmd_fill_buffer(cmd, buffers[2], 0, COUNT * size_of(f32), 0)
		rhi.cmd_bind_pipeline(cmd, pipeline)
		if independent {rhi.cmd_independent_dispatches(cmd, true)}
		for part in 0 ..< PARTS {
			params := Params{count = WORDS, scale = 2, offset = f32(part + 1)}
			rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
			rhi.cmd_bind_buffer(cmd, 1, buffers[0], u64(part * BYTES), BYTES)
			rhi.cmd_bind_buffer(cmd, 2, buffers[1], u64(part * BYTES), BYTES)
			rhi.cmd_dispatch(cmd, 1)
		}
		if independent {rhi.cmd_independent_dispatches(cmd, false)}
		params := Params{count = COUNT, scale = 3}
		rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
		rhi.cmd_bind_buffer(cmd, 1, buffers[1])
		rhi.cmd_bind_buffer(cmd, 2, buffers[2])
		rhi.cmd_dispatch(cmd, PARTS)
		if !testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d)) {return}
		rhi.device_wait_idle(d)
		result: [COUNT]f32
		read := rhi.buffer_read_slice(d, buffers[2], 0, result[:])
		if !testing.expect(t, read, rhi.device_error(d)) {return}
		for value, i in result {
			want := (input[i] * 2 + f32(i / WORDS + 1)) * 3
			if !testing.expect_value(t, value, want) {break}
		}
	}
	expect_clean(t, d)
}

// Each invocation reads what the last invocations of the previous dispatch
// wrote. No timestamp or copy separates the dispatches.
@(test)
rhi_dependent_dispatches_of_one_frame_see_each_others_writes :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	COUNT :: 1 << 16
	LINKS :: 12
	FORK :: LINKS / 2
	buffers: [3]rhi.Buffer
	for &b in buffers {
		b = rhi.buffer_create(d, {size = COUNT * size_of(u32), usage = {.Storage}, memory = .GPU, name = "chain"})
		if !testing.expect(t, b != 0, rhi.device_error(d)) {return}
	}
	defer for b in buffers {rhi.buffer_destroy(d, b)}
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("chain.comp"), name = "chain"})
	if !testing.expect(t, pipeline != 0, rhi.device_error(d)) {return}
	defer rhi.pipeline_destroy(d, pipeline)
	Params :: struct {count, rounds, pad0, pad1: u32}
	for frame in 0 ..< 2 {
		cmd, ok := rhi.frame_begin(d)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		// The second frame starts again from what the first left.
		rhi.cmd_fill_buffer(cmd, buffers[0], 0, COUNT * size_of(u32), 0)
		rhi.cmd_bind_pipeline(cmd, pipeline)
		for link in 0 ..< LINKS {
			params := Params{count = COUNT, rounds = 4096}
			rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
			rhi.cmd_bind_buffer(cmd, 1, buffers[link % 2])
			// Two independent outputs read the same link. The serial chain
			// must resume with its pipeline intact after the fork.
			fork := frame == 1 && link == FORK
			if fork {rhi.cmd_independent_dispatches(cmd, true)}
			rhi.cmd_bind_buffer(cmd, 2, buffers[(link + 1) % 2])
			rhi.cmd_dispatch(cmd, COUNT / 64)
			if fork {
				rhi.cmd_bind_buffer(cmd, 2, buffers[2])
				rhi.cmd_dispatch(cmd, COUNT / 64)
				rhi.cmd_independent_dispatches(cmd, false)
			}
		}
		if !testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d)) {return}
		rhi.device_wait_idle(d)
		result: [COUNT]u32
		testing.expect(t, rhi.buffer_read_slice(d, buffers[LINKS % 2], 0, result[:]), rhi.device_error(d))
		wrong := 0
		for value in result {if value != LINKS {wrong += 1}}
		testing.expectf(t, wrong == 0, "frame %d: %d of %d elements missed a write of the chain", frame, wrong, COUNT)
		if frame == 1 {
			testing.expect(t, rhi.buffer_read_slice(d, buffers[2], 0, result[:]), rhi.device_error(d))
			for value in result {if !testing.expect_value(t, value, u32(FORK + 1)) {break}}
		}
	}
	expect_clean(t, d)
}

// One code serves the pipelines of each set of its constants, which the
// driver compiles it with; a constant it does not declare makes no pipeline.
@(test)
rhi_pipelines_of_one_shader_differ_by_their_constants :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	code := rhi.test_shader("constant.comp")
	doubled := rhi.Shader_Constants{rhi.CONSTANT_COMP_DOUBLE}
	COUNT :: 64
	output := rhi.buffer_create(d, {size = COUNT * size_of(f32), usage = {.Storage}, memory = .GPU, name = "output"})
	testing.expect(t, output != 0, rhi.device_error(d))
	Case :: struct {constants: rhi.Shader_Constants, expected: f32}
	for c in ([]Case{{{}, 1}, {doubled, 2}, {{}, 1}}) {
		pipeline := rhi.pipeline_create_compute(d, {shader = code, constants = c.constants, name = "constant"})
		testing.expect(t, pipeline != 0, rhi.device_error(d))
		if pipeline == 0 {return}
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok, rhi.device_error(d))
		if !ok {return}
		rhi.cmd_bind_pipeline(cmd, pipeline)
		rhi.cmd_bind_buffer(cmd, 0, output)
		rhi.cmd_dispatch(cmd, 1)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		rhi.device_wait_idle(d)
		result: [COUNT]f32
		testing.expect(t, rhi.buffer_read_slice(d, output, 0, result[:]), rhi.device_error(d))
		for value, i in result {
			if value != c.expected {
				testing.expectf(t, false, "constants %v, element %d: %f != %f", c.constants, i, value, c.expected)
				break
			}
		}
		rhi.pipeline_destroy(d, pipeline)
	}
	undeclared := rhi.Shader_Constants{rhi.MAX_SHADER_CONSTANTS - 1}
	testing.expect_value(t, rhi.pipeline_create_compute(d, {shader = code, constants = undeclared, name = "undeclared"}), rhi.Pipeline(0))
	testing.expect(t, strings.contains(rhi.device_error(d), "constant"), rhi.device_error(d))
	graphics := rhi.Graphics_Pipeline_Desc{
		vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("triangle.frag"),
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "undeclared",
	}
	for stage in 0 ..< 2 {
		desc := graphics
		if stage == 0 {desc.vertex_constants = {0}} else {desc.fragment_constants = {0}}
		testing.expect_value(t, rhi.pipeline_create_graphics(d, desc), rhi.Pipeline(0))
	}
	rhi.buffer_destroy(d, output)
	expect_clean(t, d)
}

// A shader that computes in half floats rounds to halves on a device that
// runs them (Features.fp16), and keeps floats where they run as float: the
// code widened at its pipeline, which only Vulkan does: Metal always has them.
@(test)
rhi_halves_of_a_shader_are_half_or_float_as_the_device_runs_them :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	info := rhi.device_info(d)
	had := info.features.fp16
	defer info.features.fp16 = had
	COUNT :: 64
	buffer := rhi.buffer_create(d, {size = COUNT * size_of(f32), usage = {.Storage}, memory = .GPU, name = "halves"})
	testing.expect(t, buffer != 0, rhi.device_error(d))
	// 1 + 2^-12 and 2049 have no half: 1 and 2048 are the nearest.
	Value :: struct {value, half: f32}
	values := [3]Value{{1 + 1.0 / 4096, 1}, {2049, 2048}, {3, 3}}
	for fp16 in ([]bool{true, false}) {
		if fp16 && !had || !fp16 && ODIN_OS == .Darwin {continue}
		info.features.fp16 = fp16
		pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("half.comp"), name = "halves"})
		testing.expect(t, pipeline != 0, rhi.device_error(d))
		if pipeline == 0 {return}
		data: [COUNT]f32
		for &x, i in data {x = values[i % len(values)].value}
		testing.expect(t, rhi.buffer_upload_slice(d, buffer, 0, data[:]), rhi.device_error(d))
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok, rhi.device_error(d))
		if !ok {return}
		rhi.cmd_bind_pipeline(cmd, pipeline)
		rhi.cmd_bind_buffer(cmd, 0, buffer)
		rhi.cmd_dispatch(cmd, 1)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		rhi.device_wait_idle(d)
		testing.expect(t, rhi.buffer_read_slice(d, buffer, 0, data[:]), rhi.device_error(d))
		for x, i in data {
			v := values[i % len(values)]
			want := v.half if fp16 else v.value
			if x != want {testing.expectf(t, false, "fp16 %v, %f: %f, not %f", fp16, v.value, x, want);break}
		}
		rhi.pipeline_destroy(d, pipeline)
	}
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

// The lanes of a group read those beside and below them, four in a row to a
// square, on a device that has them (Features.compute_quads); elsewhere the
// same shader makes its pipeline too, and each lane reads itself.
@(test)
rhi_lanes_read_their_quad_or_themselves_as_the_device_runs_them :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	info := rhi.device_info(d)
	had := info.features.compute_quads
	defer info.features.compute_quads = had
	COUNT :: 64
	buffer := rhi.buffer_create(d, {size = COUNT * size_of(f32), usage = {.Storage}, memory = .GPU, name = "lanes"})
	testing.expect(t, buffer != 0, rhi.device_error(d))
	for quads in ([]bool{true, false}) {
		if quads && !had || !quads && ODIN_OS == .Darwin {continue}
		info.features.compute_quads = quads
		pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("quads.comp"), name = "lanes"})
		testing.expect(t, pipeline != 0, rhi.device_error(d))
		if pipeline == 0 {return}
		data: [COUNT]f32
		for &x, i in data {x = f32(i)}
		testing.expect(t, rhi.buffer_upload_slice(d, buffer, 0, data[:]), rhi.device_error(d))
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok, rhi.device_error(d))
		if !ok {return}
		rhi.cmd_bind_pipeline(cmd, pipeline)
		rhi.cmd_bind_buffer(cmd, 0, buffer)
		rhi.cmd_dispatch(cmd, 1)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		rhi.device_wait_idle(d)
		testing.expect(t, rhi.buffer_read_slice(d, buffer, 0, data[:]), rhi.device_error(d))
		for x, i in data {
			want := f32(i ~ 1) + 256 * f32(i ~ 2) if quads else f32(i) * 257
			if x != want {testing.expectf(t, false, "quads %v, lane %d: %v, not %v", quads, i, x, want);break}
		}
		rhi.pipeline_destroy(d, pipeline)
	}
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

@(test)
rhi_raster_uses_y_up_clip_space :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 64
	target := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "target"})
	pipeline := rhi.pipeline_create_graphics(d, {
		vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("triangle.frag"),
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "triangle",
	})
	testing.expect(t, pipeline != 0 && target != 0, rhi.device_error(d))
	Vertex :: struct {position, color: [4]f32}
	// Red apex at NDC y=+1 must land on the first image rows.
	vertices := [3]Vertex{
		{{-0.8, -0.8, 0.5, 1}, {0, 0, 1, 1}},
		{{0.8, -0.8, 0.5, 1}, {0, 0, 1, 1}},
		{{0, 0.9, 0.5, 1}, {1, 0, 0, 1}},
	}
	// A compute copy writes the vertices the pass reads in the same frame, and
	// nothing declares that read: the pass transitions what its draws bind.
	source := rhi.buffer_create(d, {size = size_of(vertices), usage = {.Storage}, memory = .GPU, name = "source"})
	buffer := rhi.buffer_create(d, {size = size_of(vertices), usage = {.Storage}, memory = .GPU, name = "vertices"})
	rhi.buffer_upload_slice(d, source, 0, vertices[:])
	fill := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = "fill"})
	testing.expect(t, fill != 0, rhi.device_error(d))
	// Drawn indexed from the second index: the first names a vertex there is not.
	indices := [4]u32{7, 0, 1, 2}
	index_buffer := rhi.buffer_create(d, {size = size_of(indices), usage = {.Index}, memory = .GPU, name = "indices"})
	rhi.buffer_upload_slice(d, index_buffer, 0, indices[:])
	cmd, ok := rhi.frame_begin(d)
	testing.expect(t, ok)
	if !ok {return}
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	params := Params{count = size_of(vertices) / size_of(f32), scale = 1}
	rhi.cmd_bind_pipeline(cmd, fill)
	rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
	rhi.cmd_bind_buffer(cmd, 1, source)
	rhi.cmd_bind_buffer(cmd, 2, buffer)
	rhi.cmd_dispatch(cmd, 1)
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "triangle"}
	pass.colors[0] = {texture = target, load = .Clear, store = .Store, clear = {0, 0.5, 0, 1}}
	rhi.cmd_begin_render_pass(cmd, &pass)
	rhi.cmd_bind_pipeline(cmd, pipeline)
	rhi.cmd_bind_buffer(cmd, 0, buffer)
	rhi.cmd_bind_index_buffer(cmd, index_buffer)
	rhi.cmd_draw_indexed(cmd, 3, 1, 1)
	rhi.cmd_end_render_pass(cmd)
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	rhi.device_wait_idle(d)
	pixels: [SIZE * SIZE * 4]u8
	testing.expect(t, rhi.texture_read(d, target, pixels[:]), rhi.device_error(d))
	top := (6 * SIZE + SIZE / 2) * 4
	bottom := ((SIZE - 8) * SIZE + SIZE / 2) * 4
	testing.expectf(t, pixels[top] > 150 && pixels[top + 2] < 120, "apex color near the top row: %v", pixels[top:top + 4])
	testing.expectf(t, pixels[bottom + 2] > 150 && pixels[bottom] < 120, "base color near the bottom row: %v", pixels[bottom:bottom + 4])
	testing.expectf(t, pixels[1] > 100 && pixels[0] < 10, "clear color outside the triangle: %v", pixels[0:4])
	rhi.buffer_destroy(d, buffer)
	rhi.buffer_destroy(d, source)
	rhi.buffer_destroy(d, index_buffer)
	rhi.texture_destroy(d, target)
	rhi.pipeline_destroy(d, pipeline)
	rhi.pipeline_destroy(d, fill)
	expect_clean(t, d)
}

// The cull of the draws after cmd_set_cull is the one it names, whatever the
// pipeline's, until another pipeline is bound, which brings its own back.
@(test)
rhi_cull_set_between_draws_leaves_out_the_faces_it_names :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 64
	target := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "target"})
	desc := rhi.Graphics_Pipeline_Desc{
		vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("triangle.frag"),
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "triangle of no cull",
	}
	both := rhi.pipeline_create_graphics(d, desc)
	desc.cull, desc.name = .Back, "triangle of back cull"
	back := rhi.pipeline_create_graphics(d, desc)
	testing.expect(t, both != 0 && back != 0 && target != 0, rhi.device_error(d))
	Vertex :: struct {position, color: [4]f32}
	// A triangle in each quarter of the target, counter-clockwise (facing the
	// view) or clockwise, in the order of the draws below.
	Quarter :: struct {center: [2]f32, facing: bool}
	quarters := [5]Quarter{{{-0.5, 0.5}, false}, {{0.5, 0.5}, false}, {{-0.5, -0.5}, true}, {{0.5, -0.5}, true}, {{0.5, -0.5}, false}}
	vertices: [15]Vertex
	for q, i in quarters {
		corners := [3][2]f32{{-0.3, -0.3}, {0.3, -0.3}, {0, 0.3}}
		if !q.facing {corners[1], corners[2] = corners[2], corners[1]}
		color := [4]f32{0, 1, 0, 1} if i == 4 else {1, 0, 0, 1}
		for c, k in corners {vertices[i * 3 + k] = {{q.center.x + c.x, q.center.y + c.y, 0.5, 1}, color}}
	}
	buffer := rhi.buffer_create(d, {size = size_of(vertices), usage = {.Storage}, memory = .GPU, name = "vertices"})
	rhi.buffer_upload_slice(d, buffer, 0, vertices[:])
	indices: [15]u32
	for &index, i in indices {index = u32(i)}
	index_buffer := rhi.buffer_create(d, {size = size_of(indices), usage = {.Index}, memory = .GPU, name = "indices"})
	rhi.buffer_upload_slice(d, index_buffer, 0, indices[:])
	cmd, ok := rhi.frame_begin(d)
	testing.expect(t, ok)
	if !ok {return}
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "cull"}
	pass.colors[0] = {texture = target, load = .Clear, store = .Store, clear = {0, 0, 0, 1}}
	rhi.cmd_begin_render_pass(cmd, &pass)
	rhi.cmd_bind_pipeline(cmd, both)
	rhi.cmd_bind_buffer(cmd, 0, buffer)
	rhi.cmd_bind_index_buffer(cmd, index_buffer)
	rhi.cmd_set_cull(cmd, .Back)
	rhi.cmd_draw_indexed(cmd, 3, 1, 0)  // top left, turned away: left out
	rhi.cmd_set_cull(cmd, .Front)
	rhi.cmd_draw_indexed(cmd, 3, 1, 3)  // top right, turned away: drawn
	rhi.cmd_draw_indexed(cmd, 3, 1, 6)  // bottom left, facing: left out
	rhi.cmd_bind_pipeline(cmd, back)
	rhi.cmd_bind_buffer(cmd, 0, buffer)
	rhi.cmd_draw_indexed(cmd, 3, 1, 9)  // bottom right, facing: drawn by the cull of the pipeline
	rhi.cmd_draw_indexed(cmd, 3, 1, 12) // green over it, turned away: left out, so it stays red
	rhi.cmd_end_render_pass(cmd)
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	rhi.device_wait_idle(d)
	pixels: [SIZE * SIZE * 4]u8
	testing.expect(t, rhi.texture_read(d, target, pixels[:]), rhi.device_error(d))
	red :: proc(pixels: []u8, x, y: int) -> bool {i := (y * SIZE + x) * 4; return pixels[i] > 200 && pixels[i + 1] < 50}
	drawn := [4]bool{red(pixels[:], 16, 16), red(pixels[:], 48, 16), red(pixels[:], 16, 48), red(pixels[:], 48, 48)}
	testing.expectf(t, drawn == {false, true, false, true}, "drawn in the top left, top right, bottom left and bottom right: %v", drawn)
	rhi.buffer_destroy(d, buffer)
	rhi.buffer_destroy(d, index_buffer)
	rhi.texture_destroy(d, target)
	rhi.pipeline_destroy(d, both)
	rhi.pipeline_destroy(d, back)
	expect_clean(t, d)
}

// A pass draws into one mip of a texture while it samples another, and into
// one layer of an array while the others keep what they had.
@(test)
rhi_a_pass_draws_into_one_mip_or_layer_of_a_texture :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 8
	chain := rhi.texture_create(d, {width = SIZE, height = SIZE, mip_levels = 2, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "chain"})
	array := rhi.texture_create(d, {width = SIZE, height = SIZE, layers = 2, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "array"})
	small := rhi.texture_create(d, {width = SIZE / 2, height = SIZE / 2, format = .RGBA8_Unorm, usage = {.Sampled, .Transfer_Src}, name = "second mip"})
	sampler := rhi.sampler_create(d, {filter = .Nearest, name = "point"})
	pipeline := rhi.pipeline_create_graphics(d, {
		vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("sample.frag"),
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "sample",
	})
	testing.expect(t, chain != 0 && array != 0 && small != 0 && pipeline != 0, rhi.device_error(d))
	texels: [SIZE * SIZE * 4]u8
	for i in 0 ..< SIZE * SIZE {texels[i * 4], texels[i * 4 + 1], texels[i * 4 + 2], texels[i * 4 + 3] = 200, 100, 50, 255}
	testing.expect(t, rhi.texture_upload(d, chain, texels[:], SIZE * 4), rhi.device_error(d))
	Vertex :: struct {position, color: [4]f32}
	// One triangle over the target; the color is where it samples.
	vertices := [3]Vertex{{{-1, -1, 0.5, 1}, {0.5, 0.5, 0, 1}}, {{3, -1, 0.5, 1}, {0.5, 0.5, 0, 1}}, {{-1, 3, 0.5, 1}, {0.5, 0.5, 0, 1}}}
	buffer := rhi.buffer_create(d, {size = size_of(vertices), usage = {.Storage}, memory = .GPU, name = "vertices"})
	rhi.buffer_upload_slice(d, buffer, 0, vertices[:])
	cmd, ok := rhi.frame_begin(d)
	testing.expect(t, ok)
	if !ok {return}
	Case :: struct {target: rhi.Texture, mip, layer: u32, draw: bool}
	cases := [?]Case{{chain, 1, 0, true}, {array, 0, 0, false}, {array, 0, 1, true}}
	for c in cases {
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "into one part"}
		pass.colors[0] = {texture = c.target, mip = c.mip, layer = c.layer, load = .Clear, store = .Store, clear = {0, 0.25, 0, 1}}
		rhi.cmd_begin_render_pass(cmd, &pass)
		if c.draw {
			rhi.cmd_bind_pipeline(cmd, pipeline)
			rhi.cmd_bind_buffer(cmd, 0, buffer)
			rhi.cmd_bind_texture(cmd, 1, chain, 0)
			rhi.cmd_bind_sampler(cmd, 2, sampler)
			rhi.cmd_draw(cmd, 3)
		}
		rhi.cmd_end_render_pass(cmd)
	}
	rhi.cmd_copy_texture(cmd, chain, small, src_mip = 1)
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	rhi.device_wait_idle(d)
	seen: [SIZE * SIZE * 4]u8
	testing.expect(t, rhi.texture_read(d, small, seen[:SIZE * SIZE]), rhi.device_error(d))
	testing.expectf(t, mem.compare(seen[:SIZE * SIZE], texels[:SIZE * SIZE]) == 0, "the second mip holds what the first had: %v", seen[:4])
	testing.expect(t, rhi.texture_read(d, chain, seen[:]), rhi.device_error(d))
	testing.expectf(t, seen == texels, "the sampled mip keeps its texels: %v", seen[:4])
	testing.expect(t, rhi.texture_read(d, array, seen[:]), rhi.device_error(d))
	testing.expectf(t, [4]u8{seen[0], seen[1], seen[2], seen[3]} == {0, 64, 0, 255}, "the layer the pass did not draw into keeps its clear: %v", seen[:4])
	rhi.buffer_destroy(d, buffer)
	for texture in ([]rhi.Texture{chain, array, small}) {rhi.texture_destroy(d, texture)}
	rhi.sampler_destroy(d, sampler)
	rhi.pipeline_destroy(d, pipeline)
	expect_clean(t, d)
}

// The slot image.comp reads its source at: past the 32 a word of bits holds.
IMAGE_SOURCE_SLOT :: 35
#assert(IMAGE_SOURCE_SLOT >= 32 && IMAGE_SOURCE_SLOT < rhi.MAX_BINDING_SLOTS)

@(test)
rhi_storage_image_after_upload_and_frames :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 16
	source := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Sampled}, name = "source"})
	target := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA16_Float, usage = {.Storage, .Sampled, .Transfer_Src}, name = "target"})
	sampler := rhi.sampler_create(d, {filter = .Nearest, name = "point"})
	pixels: [SIZE * SIZE * 4]u8
	for i in 0 ..< SIZE * SIZE {pixels[i * 4] = 100; pixels[i * 4 + 1] = 50; pixels[i * 4 + 3] = 255}
	testing.expect(t, rhi.texture_upload(d, source, pixels[:], SIZE * 4), rhi.device_error(d))
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("image.comp"), name = "image"})
	// Several frames in flight reuse ring memory and the same image.
	for _ in 0 ..< 5 {
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok)
		if !ok {return}
		rhi.cmd_timestamp(cmd, "image")
		rhi.cmd_bind_pipeline(cmd, pipeline)
		rhi.cmd_bind_texture(cmd, IMAGE_SOURCE_SLOT, source)
		rhi.cmd_bind_sampler(cmd, 1, sampler)
		rhi.cmd_bind_texture(cmd, 2, target)
		rhi.cmd_dispatch(cmd, SIZE / 8, SIZE / 8)
		rhi.cmd_timestamp(cmd, "end")
		testing.expect(t, rhi.frame_end(d, cmd))
	}
	rhi.device_wait_idle(d)
	out: [SIZE * SIZE * 8]u8
	testing.expect(t, rhi.texture_read(d, target, out[:]), rhi.device_error(d))
	halves := transmute([SIZE * SIZE * 4]u16)out
	red := half_to_f32(halves[0])
	testing.expectf(t, math.abs(red - 200.0 / 255.0) < 0.01, "storage image result %f", red)
	rhi.pipeline_destroy(d, pipeline)
	rhi.sampler_destroy(d, sampler)
	rhi.texture_destroy(d, source)
	rhi.texture_destroy(d, target)
	expect_clean(t, d)
}

// A texture of the table that a dispatch writes is read through the table
// after that write, in another encoder of its frame (after a copy) or in the
// same one, and in the frame after it.
@(test)
rhi_a_table_read_sees_what_a_dispatch_of_its_frame_wrote :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 16
	ENTRY :: 5
	sources: [2]rhi.Texture
	for &source, k in sources {
		source = rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Sampled}, name = "source"})
		pixels: [SIZE * SIZE * 4]u8
		for i in 0 ..< SIZE * SIZE {pixels[i * 4] = 100 if k == 0 else 50; pixels[i * 4 + 3] = 255}
		testing.expect(t, rhi.texture_upload(d, source, pixels[:], SIZE * 4), rhi.device_error(d))
	}
	target := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA16_Float, usage = {.Storage, .Sampled}, name = "written"})
	point := rhi.sampler_create(d, {filter = .Nearest, name = "point"})
	image := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("image.comp"), name = "image"})
	table := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("table.comp"), name = "table"})
	queries := rhi.buffer_create(d, {size = 8 * size_of([4]f32), usage = {.Storage}, name = "queries"})
	results := rhi.buffer_create(d, {size = 8 * size_of([4]f32), usage = {.Storage}, name = "results"})
	scratch := rhi.buffer_create(d, {size = 64, usage = {.Storage}, name = "scratch"})
	defer {
		for source in sources {rhi.texture_destroy(d, source)}
		rhi.texture_destroy(d, target)
		rhi.sampler_destroy(d, point)
		rhi.pipeline_destroy(d, image)
		rhi.pipeline_destroy(d, table)
		for b in ([]rhi.Buffer{queries, results, scratch}) {rhi.buffer_destroy(d, b)}
	}
	if !testing.expect(t, target != 0 && image != 0 && table != 0 && queries != 0 && results != 0 && scratch != 0, rhi.device_error(d)) {return}
	input: [8][4]f32
	for &q in input {q = {0.5, 0.5, ENTRY, 0}}
	testing.expect(t, rhi.buffer_upload_slice(d, queries, 0, input[:]), rhi.device_error(d))
	write :: proc(cmd: ^rhi.Command_List, image: rhi.Pipeline, source, target: rhi.Texture, point: rhi.Sampler) {
		rhi.cmd_bind_pipeline(cmd, image)
		rhi.cmd_bind_texture(cmd, IMAGE_SOURCE_SLOT, source)
		rhi.cmd_bind_sampler(cmd, 1, point)
		rhi.cmd_bind_texture(cmd, 2, target)
		rhi.cmd_dispatch(cmd, SIZE / 8, SIZE / 8)
		rhi.cmd_barrier_texture(cmd, target, .Shader_Read)
	}
	cmd, ok := rhi.frame_begin(d)
	if !testing.expect(t, ok, rhi.device_error(d)) {return}
	write(cmd, image, sources[0], target, point)
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	testing.expect(t, rhi.texture_table_set(d, ENTRY, target), rhi.device_error(d))
	Case :: struct {source: int, copy_between: bool, expected: f32}
	for c, frame in ([]Case{{1, true, 100.0 / 255}, {0, false, 200.0 / 255}, {1, false, 100.0 / 255}}) {
		cmd, ok = rhi.frame_begin(d)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		write(cmd, image, sources[c.source], target, point)
		if c.copy_between {rhi.cmd_fill_buffer(cmd, scratch, 0, 64, 0)}
		rhi.cmd_bind_pipeline(cmd, table)
		rhi.cmd_bind_sampler(cmd, 2, point)
		rhi.cmd_bind_buffer(cmd, 3, queries)
		rhi.cmd_bind_buffer(cmd, 4, results)
		rhi.cmd_dispatch(cmd, 1)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		rhi.device_wait_idle(d)
		output: [8][4]f32
		testing.expect(t, rhi.buffer_read_slice(d, results, 0, output[:]), rhi.device_error(d))
		testing.expectf(t, abs(output[0].r - c.expected) < 0.01, "frame %d: the table read %v, not what the dispatch wrote (%f)", frame, output[0], c.expected)
	}
	expect_clean(t, d)
}

@(private = "file")
half_to_f32 :: proc(h: u16) -> f32 {
	return f32(transmute(f16)h)
}

@(test)
rhi_texture_table_is_indexed_per_invocation :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	red := rhi.texture_create(d, {width = 2, height = 2, mip_levels = 2, format = .RGBA8_Unorm, usage = {.Sampled}, name = "red"})
	gray := rhi.texture_create(d, {width = 1, height = 1, format = .RGBA8_Srgb, usage = {.Sampled}, name = "srgb gray"})
	testing.expect(t, red != 0 && gray != 0, rhi.device_error(d))
	red_pixels := [16]u8{255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255}
	blue_pixel := [4]u8{0, 0, 255, 255}
	gray_pixel := [4]u8{128, 128, 128, 255}
	testing.expect(t, rhi.texture_upload_levels(d, red, {red_pixels[:], blue_pixel[:]}), rhi.device_error(d))
	testing.expect(t, rhi.texture_upload_levels(d, gray, {gray_pixel[:]}), rhi.device_error(d))
	testing.expect(t, rhi.texture_table_set(d, 3, red), rhi.device_error(d))
	testing.expect(t, rhi.texture_table_set(d, rhi.TEXTURE_TABLE_FIRST - 1, gray), rhi.device_error(d))
	testing.expect(t, !rhi.texture_table_set(d, u32(rhi.texture_table_limit(d)), gray), "an index past what the table grows to is rejected")
	target := rhi.texture_create(d, {width = 1, height = 1, format = .RGBA8_Unorm, usage = {.Sampled, .Color_Target}, name = "target"})
	testing.expect(t, !rhi.texture_table_set(d, 4, target), "a render target cannot enter the table")

	sampler := rhi.sampler_create(d, {filter = .Linear, mip_filter = .Linear, address = .Repeat, anisotropy = 8, name = "table"})
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("table.comp"), name = "table"})
	queries := rhi.buffer_create(d, {size = 8 * size_of([4]f32), usage = {.Storage}, name = "queries"})
	results := rhi.buffer_create(d, {size = 8 * size_of([4]f32), usage = {.Storage}, name = "results"})
	testing.expect(t, sampler != 0 && pipeline != 0 && queries != 0 && results != 0, rhi.device_error(d))
	// uv, table index, lod
	last :: f32(rhi.TEXTURE_TABLE_FIRST - 1)
	input := [8][4]f32{{0.5, 0.5, 3, 0}, {0.5, 0.5, 3, 1}, {0.5, 0.5, last, 0}, {0.5, 0.5, 0, 0}, {0.5, 0.5, 3, 0}, {0.5, 0.5, last, 0}, {0.5, 0.5, 50, 0}, {7.5, -3.5, 3, 0}}
	testing.expect(t, rhi.buffer_upload_slice(d, queries, 0, input[:]), rhi.device_error(d))
	run :: proc(t: ^testing.T, d: ^rhi.Device, pipeline: rhi.Pipeline, sampler: rhi.Sampler, queries, results: rhi.Buffer) -> (output: [8][4]f32) {
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok, rhi.device_error(d))
		if !ok {return}
		rhi.cmd_bind_pipeline(cmd, pipeline)
		rhi.cmd_bind_sampler(cmd, 2, sampler)
		rhi.cmd_bind_buffer(cmd, 3, queries)
		rhi.cmd_bind_buffer(cmd, 4, results)
		rhi.cmd_dispatch(cmd, 1)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		rhi.device_wait_idle(d)
		testing.expect(t, rhi.buffer_read_slice(d, results, 0, output[:]), rhi.device_error(d))
		return
	}
	near :: proc(a, b: [4]f32) -> bool {
		for i in 0 ..< 4 {if abs(a[i] - b[i]) > 0.01 {return false}}
		return true
	}
	output := run(t, d, pipeline, sampler, queries, results)
	testing.expectf(t, near(output[0], {1, 0, 0, 1}), "entry 3, mip 0: %v", output[0])
	testing.expectf(t, near(output[1], {0, 0, 1, 1}), "entry 3, mip 1: %v", output[1])
	testing.expectf(t, near(output[2], {0.2158, 0.2158, 0.2158, 1}), "an sRGB texture is decoded to linear: %v", output[2])
	testing.expectf(t, near(output[3], {1, 1, 1, 1}), "an entry never set is white: %v", output[3])
	testing.expectf(t, near(output[4], {1, 0, 0, 1}) && near(output[5], output[2]), "neighbouring invocations keep their own entries: %v %v", output[4], output[5])
	testing.expectf(t, near(output[7], {1, 0, 0, 1}), "coordinates outside 0..1 repeat: %v", output[7])

	// An entry past the table, after frames read it, grows it twice; the
	// entries it had keep their textures and the new ones start white.
	far :: rhi.TEXTURE_TABLE_FIRST * 3 + 1
	testing.expect(t, rhi.texture_upload_levels(d, red, {red_pixels[:], blue_pixel[:]}), rhi.device_error(d))
	testing.expect(t, rhi.texture_table_set(d, far, red), rhi.device_error(d))
	input[6] = {0.5, 0.5, f32(far), 0}
	input[3] = {0.5, 0.5, f32(far - 1), 0}
	testing.expect(t, rhi.buffer_upload_slice(d, queries, 0, input[:]), rhi.device_error(d))
	output = run(t, d, pipeline, sampler, queries, results)
	testing.expectf(t, near(output[6], {1, 0, 0, 1}), "an entry the table grew to: %v", output[6])
	testing.expectf(t, near(output[0], {1, 0, 0, 1}) && near(output[2], {0.2158, 0.2158, 0.2158, 1}), "the entries before it stay: %v %v", output[0], output[2])
	testing.expectf(t, near(output[3], {1, 1, 1, 1}), "an entry the table grew without setting is white: %v", output[3])

	// A destroyed texture leaves its entries white instead of dangling.
	testing.expect(t, rhi.texture_upload_levels(d, red, {red_pixels[:], blue_pixel[:]}), rhi.device_error(d))
	rhi.texture_destroy(d, red)
	output = run(t, d, pipeline, sampler, queries, results)
	testing.expectf(t, near(output[0], {1, 1, 1, 1}) && near(output[6], {1, 1, 1, 1}), "entries 3 and far after their texture was destroyed: %v %v", output[0], output[6])
	testing.expectf(t, near(output[2], {0.2158, 0.2158, 0.2158, 1}), "the other entries stay: %v", output[2])
	// And a texture in one entry too.
	rhi.texture_destroy(d, gray)
	output = run(t, d, pipeline, sampler, queries, results)
	testing.expectf(t, near(output[2], {1, 1, 1, 1}), "the entry of a texture in one entry after it was destroyed: %v", output[2])
	expect_clean(t, d)
}

// Pipelines made on other threads while the render thread records frames
// with another one, as a reload of the shaders does: every one is made, and
// the device holds them as if one thread had made them.
@(test)
rhi_pipelines_are_made_on_other_threads_while_frames_are_recorded :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	THREADS :: 3
	EACH :: 8
	Maker :: struct {d: ^rhi.Device, pipelines: [2 * EACH]rhi.Pipeline}
	make_pipelines :: proc(m: ^Maker) {
		defer free_all(context.temp_allocator)
		for i in 0 ..< EACH {
			m.pipelines[2 * i] = rhi.pipeline_create_compute(m.d, {shader = rhi.test_shader("fill.comp"), name = "fill on a thread"})
			m.pipelines[2 * i + 1] = rhi.pipeline_create_graphics(m.d, {
				vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("triangle.frag"),
				color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "triangle on a thread",
			})
		}
	}
	fill := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = "fill"})
	values := [64]f32{}
	buffer := rhi.buffer_create(d, {size = size_of(values), usage = {.Storage}, memory = .GPU, name = "values"})
	testing.expect(t, fill != 0 && buffer != 0, rhi.device_error(d))
	makers: [THREADS]Maker
	threads: [THREADS]^thread.Thread
	for &maker, i in makers {
		maker.d = d
		threads[i] = thread.create_and_start_with_poly_data(&maker, make_pipelines)
	}
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	for _ in 0 ..< 16 {
		cmd, ok := rhi.frame_begin(d)
		testing.expect(t, ok, rhi.device_error(d))
		if !ok {break}
		params := Params{count = len(values), scale = 1, offset = 1}
		rhi.cmd_bind_pipeline(cmd, fill)
		rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
		rhi.cmd_bind_buffer(cmd, 1, buffer)
		rhi.cmd_bind_buffer(cmd, 2, buffer)
		rhi.cmd_dispatch(cmd, 1)
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	}
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	seen := make(map[rhi.Pipeline]bool, context.temp_allocator)
	for maker in makers {
		for pipeline in maker.pipelines {
			testing.expect(t, pipeline != 0 && !seen[pipeline], "every pipeline is made, each with a handle of its own")
			seen[pipeline] = true
		}
	}
	testing.expect_value(t, rhi.device_stats(d).pipelines, 1 + THREADS * 2 * EACH)
	for maker in makers {for pipeline in maker.pipelines {rhi.pipeline_destroy(d, pipeline)}}
	rhi.pipeline_destroy(d, fill)
	rhi.buffer_destroy(d, buffer)
	rhi.device_wait_idle(d)
	testing.expect_value(t, rhi.device_stats(d).pipelines, 0)
	expect_clean(t, d)
}

// Devices made, used and destroyed one after another and then at the same
// time by several threads, as the tests of a package or the sessions of a tool
// do: the loader lock of the application keeps the Vulkan loader to one of
// them at a time. The NVIDIA driver of Windows ended the process within a few
// devices in a row when none other was alive (shared_device.keep_one).
@(test)
rhi_devices_are_created_and_destroyed_in_turn_and_on_several_threads :: proc(t: ^testing.T) {
	THREADS :: 4
	ROUNDS :: 3
	IN_TURN :: 24
	Shared :: struct {
		lock:                               sync.Mutex,
		created, refused, wrong, complaints: i64,
	}
	use :: proc(shared: ^Shared, round: int) {
		d, _ := rhi.device_create({app_name = "mirai rhi threads", validation = true, upload_bytes_per_frame = 1 << 20, loader_lock = &shared.lock})
		if d == nil {
			intrinsics.atomic_add(&shared.refused, 1)
			return
		}
		values, echo: [256]u32
		for &value, at in values {value = u32(at * (round + 3))}
		buffer := rhi.buffer_create(d, {size = size_of(values), usage = {.Storage}, memory = .GPU, name = "threads"})
		if buffer == 0 || !rhi.buffer_upload_slice(d, buffer, 0, values[:]) || !rhi.buffer_read_slice(d, buffer, 0, echo[:]) || echo != values {
			intrinsics.atomic_add(&shared.wrong, 1)
		}
		intrinsics.atomic_add(&shared.complaints, i64(rhi.device_validation_errors(d)))
		rhi.device_destroy(d)
		intrinsics.atomic_add(&shared.created, 1)
	}
	work :: proc(shared: ^Shared) {
		defer free_all(context.temp_allocator)
		for round in 0 ..< ROUNDS {use(shared, round)}
	}
	// One device first: without a GPU the test has nothing to say.
	first := test_device(t)
	if first == nil {return}
	rhi.device_destroy(first)
	shared: Shared
	for round in 0 ..< IN_TURN {use(&shared, round)}
	threads: [THREADS]^thread.Thread
	for &worker in threads {worker = thread.create_and_start_with_poly_data(&shared, work)}
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect_value(t, shared.created, IN_TURN + THREADS * ROUNDS)
	testing.expect_value(t, shared.refused, 0)
	testing.expect_value(t, shared.wrong, 0)
	testing.expect_value(t, shared.complaints, 0)
}

@(test)
a_shared_texture_shows_on_another_device_what_its_owner_wrote :: proc(t: ^testing.T) {
	owner := test_device(t)
	if owner == nil {return}
	defer rhi.device_destroy(owner)
	other := test_device(t)
	if other == nil {return}
	defer rhi.device_destroy(other)
	if !rhi.device_shares_textures(owner) {fmt.eprintln("shared textures skipped: the device cannot share them"); return}
	SIDE :: 8
	desc := rhi.Texture_Desc{width = SIDE, height = SIDE, format = .BGRA8_Srgb, usage = {.Color_Target, .Sampled}, name = "shared"}
	texture, shared := rhi.texture_create_shared(owner, desc)
	testing.expect(t, texture != 0 && shared != 0, rhi.device_error(owner))
	pixels: [SIDE * SIDE * 4]u8
	for &p, i in pixels {p = u8(i * 7)}
	testing.expect(t, rhi.texture_upload(owner, texture, pixels[:], SIDE * 4), rhi.device_error(owner))
	// Its owner leaves it ready to be sampled, as the renderer does with its output.
	cmd := rhi.immediate_begin(owner)
	rhi.cmd_barrier_texture(cmd, texture, .Shader_Read)
	testing.expect(t, rhi.immediate_end(owner, cmd))
	opened := rhi.texture_open_shared(other, {width = SIDE, height = SIDE, format = .BGRA8_Srgb, usage = {.Sampled}, name = "opened"}, shared)
	testing.expect(t, opened != 0, rhi.device_error(other))
	seen: [SIDE * SIDE * 4]u8
	testing.expect(t, rhi.texture_read(other, opened, seen[:]), rhi.device_error(other))
	testing.expect(t, seen == pixels, "the opened texture holds what its owner wrote")
	testing.expect(t, rhi.texture_open_shared(other, {width = SIDE * 2, height = SIDE, format = .BGRA8_Srgb, usage = {.Sampled}, name = "wrong"}, shared) == 0, "another size is refused")
	testing.expect(t, rhi.texture_open_shared(other, {width = SIDE, height = SIDE, format = .RGBA8_Unorm, usage = {.Sampled}, name = "wrong"}, shared) == 0, "another format is refused")
	rhi.texture_destroy(other, opened)
	rhi.texture_destroy(owner, texture)
	expect_clean(t, owner)
	expect_clean(t, other)
}

// A region of a texture takes the texels given and leaves the rest as it was;
// one outside the mip, or across the blocks of a compressed format, is refused.
@(test)
rhi_texture_upload_writes_a_region_alone :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 8
	texture := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Sampled, .Transfer_Src}, name = "regions"})
	testing.expect(t, texture != 0, rhi.device_error(d))
	gray: [SIZE * SIZE * 4]u8
	for &b in gray {b = 40}
	testing.expect(t, rhi.texture_upload(d, texture, gray[:], SIZE * 4), rhi.device_error(d))
	// The texels of the region in an image of the whole texture, rows SIZE*4 apart.
	whole: [SIZE * SIZE * 4]u8
	for y in 2 ..< 5 {for x in 3 ..< 7 {whole[(y * SIZE + x) * 4] = 200; whole[(y * SIZE + x) * 4 + 3] = 255}}
	region := rhi.Texture_Region{3, 2, 4, 3}
	testing.expect(t, rhi.texture_upload(d, texture, whole[(2 * SIZE + 3) * 4:], SIZE * 4, 0, region), rhi.device_error(d))
	out: [SIZE * SIZE * 4]u8
	testing.expect(t, rhi.texture_read(d, texture, out[:]), rhi.device_error(d))
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			inside := x >= 3 && x < 7 && y >= 2 && y < 5
			testing.expectf(t, out[(y * SIZE + x) * 4] == (200 if inside else 40), "texel %d,%d is %d", x, y, out[(y * SIZE + x) * 4])
		}
	}
	testing.expect(t, !rhi.texture_upload(d, texture, whole[:], SIZE * 4, 0, {6, 0, 4, 1}), "a region past the edge")
	desc := rhi.Texture_Desc{width = 16, height = 16, format = .BC1_Unorm}
	_, whole_blocks := rhi.texture_region_resolve(desc, 0, {4, 8, 8, 4})
	_, cut := rhi.texture_region_resolve(desc, 0, {2, 0, 4, 4})
	testing.expect(t, whole_blocks && !cut, "a compressed region keeps whole blocks")
	resolved, _ := rhi.texture_region_resolve(desc, 1, {})
	testing.expect_value(t, resolved, rhi.Texture_Region{0, 0, 8, 8})
	rhi.texture_destroy(d, texture)
	expect_clean(t, d)
}

// Uploads in a row that do not wait for the GPU each arrive whole, those
// larger than the staging kept between uploads too.
@(test)
rhi_uploads_in_a_row_arrive_whole_at_any_size :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZES :: [?]u32{16, 256, 384, 1024, 1024}
	textures: [len(SIZES)]rhi.Texture
	for side, i in SIZES {
		texels := make([]u8, side * side * 4)
		defer delete(texels)
		for &b in texels {b = u8(10 + 40 * i)}
		textures[i] = rhi.texture_create(d, {width = side, height = side, format = .RGBA8_Unorm, usage = {.Sampled, .Transfer_Src}, name = "uploaded"})
		testing.expect(t, textures[i] != 0 && rhi.texture_upload(d, textures[i], texels, side * 4), rhi.device_error(d))
	}
	words := make([]u32, 1 << 20)
	defer delete(words)
	for &w, i in words {w = u32(i)}
	buffer := rhi.buffer_create(d, {size = u64(len(words) * 4), usage = {.Storage}, memory = .GPU, name = "uploaded"})
	testing.expect(t, buffer != 0 && rhi.buffer_upload_slice(d, buffer, 0, words), rhi.device_error(d))
	// Wrap the slots before reading back. Alternate retained and one-shot
	// bytes at the same slot, and read the last word of each allocation.
	for i in 0..<132 {
		words[i] = 0xff000000 + u32(i)
		if i < 64 {
			testing.expect(t, rhi.buffer_upload_slice(d, buffer, u64(i * 4), words[i:i+1]), rhi.device_error(d))
			continue
		}
		size := u64(16) + (1 << 20 if i % 5 == 0 else 0)
		cmd, staging := rhi.immediate_upload_begin(d, size)
		testing.expect(t, cmd != nil && staging.ptr != nil && staging.size == size, rhi.device_error(d))
		if cmd == nil {return}
		(cast([^]u32)staging.ptr)[size / 4 - 1] = words[i]
		rhi.cmd_copy_buffer(cmd, staging.buffer, staging.offset + size - 4, buffer, u64(i * 4), 4)
		testing.expect(t, rhi.immediate_end(d, cmd, wait = false), rhi.device_error(d))
	}
	for side, i in SIZES {
		out := make([]u8, side * side * 4)
		defer delete(out)
		testing.expect(t, rhi.texture_read(d, textures[i], out), rhi.device_error(d))
		wrong := 0
		for b in out {wrong += int(b != u8(10 + 40 * i))}
		testing.expectf(t, wrong == 0, "%d of the bytes of the %dx%d texture are not those uploaded", wrong, side, side)
		rhi.texture_destroy(d, textures[i])
	}
	echo := make([]u32, len(words))
	defer delete(echo)
	testing.expect(t, rhi.buffer_read_slice(d, buffer, 0, echo), rhi.device_error(d))
	moved := 0
	for w, i in echo {moved += int(w != words[i])}
	testing.expectf(t, moved == 0, "%d of the words of the buffer are not those uploaded", moved)
	rhi.buffer_destroy(d, buffer)
	expect_clean(t, d)
}

// A texture takes on the GPU the bytes of another as they are, into its own
// sRGB encoding too, each time it is copied; one of another size is refused
// and keeps what it had, and takes the mip of a chain of its size.
@(test)
rhi_copy_texture_carries_the_bytes_into_another_texture :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 8
	source := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "copy source"})
	encoded := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Srgb, usage = {.Sampled}, name = "copy into sRGB"})
	same := rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Sampled}, name = "copy into its format"})
	small := rhi.texture_create(d, {width = SIZE / 2, height = SIZE / 2, format = .RGBA8_Unorm, usage = {.Sampled}, name = "copy into a smaller one"})
	testing.expect(t, source != 0 && encoded != 0 && same != 0 && small != 0, rhi.device_error(d))
	gray: [SIZE * SIZE * 4]u8
	for &b in gray {b = 40}
	for texture in ([]rhi.Texture{encoded, same}) {testing.expect(t, rhi.texture_upload(d, texture, gray[:], SIZE * 4), rhi.device_error(d))}
	testing.expect(t, rhi.texture_upload(d, small, gray[:SIZE * SIZE], SIZE * 2), rhi.device_error(d))
	texels, seen: [SIZE * SIZE * 4]u8
	// Twice: the second copy finds on Metal the view the first one made.
	for round in 0 ..< 2 {
		for &b, i in texels {b = u8(i * 7 + round * 31)}
		testing.expect(t, rhi.texture_upload(d, source, texels[:], SIZE * 4), rhi.device_error(d))
		cmd := rhi.immediate_begin(d)
		rhi.cmd_copy_texture(cmd, source, encoded)
		rhi.cmd_copy_texture(cmd, source, same)
		rhi.cmd_copy_texture(cmd, source, small)
		rhi.cmd_copy_texture(cmd, source, source)
		for texture in ([]rhi.Texture{source, encoded, same}) {rhi.cmd_barrier_texture(cmd, texture, .Shader_Read)}
		testing.expect(t, rhi.immediate_end(d, cmd), rhi.device_error(d))
		for texture in ([]rhi.Texture{encoded, same, source}) {
			testing.expect(t, rhi.texture_read(d, texture, seen[:]), rhi.device_error(d))
			testing.expectf(t, seen == texels, "round %d: a texture holds the bytes of the source", round)
		}
	}
	testing.expect(t, rhi.texture_read(d, small, seen[:SIZE * SIZE]), rhi.device_error(d))
	for b in seen[:SIZE * SIZE] {if b != 40 {testing.expect(t, false, "a texture of another size keeps what it had"); break}}
	// A mip of a chain into the first of a texture of its size.
	chain := rhi.texture_create(d, {width = SIZE, height = SIZE, mip_levels = 2, format = .RGBA8_Unorm, usage = {.Sampled}, name = "copy chain"})
	second: [SIZE * SIZE]u8
	for &b, i in second {b = u8(i * 3 + 1)}
	testing.expect(t, chain != 0 && rhi.texture_upload_levels(d, chain, {texels[:], second[:]}), rhi.device_error(d))
	cmd := rhi.immediate_begin(d)
	rhi.cmd_copy_texture(cmd, chain, small, src_mip = 1)
	for texture in ([]rhi.Texture{chain, small}) {rhi.cmd_barrier_texture(cmd, texture, .Shader_Read)}
	testing.expect(t, rhi.immediate_end(d, cmd), rhi.device_error(d))
	testing.expect(t, rhi.texture_read(d, small, seen[:SIZE * SIZE]), rhi.device_error(d))
	testing.expect(t, mem.compare(seen[:SIZE * SIZE], second[:]) == 0, "the smaller texture holds the second mip of the chain")
	for texture in ([]rhi.Texture{source, encoded, same, small, chain}) {rhi.texture_destroy(d, texture)}
	expect_clean(t, d)
}

// A cube and an array take every layer of each level in one upload, as
// HDR or 16-bit texels and as BC6H where the device samples blocks; the
// table of 2D textures refuses them, and a cube needs square faces.
@(test)
rhi_cubes_and_arrays_take_every_layer_of_each_level :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIDE :: 4
	cube := rhi.texture_create(d, {width = SIDE, height = SIDE, layers = 6, cube = true, mip_levels = 2, format = .RGBA16_Float, usage = {.Sampled, .Transfer_Src}, name = "cube"})
	testing.expect(t, cube != 0, rhi.device_error(d))
	faces: [SIDE * SIDE * 8 * 6]u8
	for face in 0 ..< 6 {for at in 0 ..< SIDE * SIDE {faces[(face * SIDE * SIDE + at) * 8 + 1] = u8(0x3c + face)}}
	testing.expect(t, rhi.texture_upload(d, cube, faces[:], SIDE * 8), rhi.device_error(d))
	testing.expect(t, rhi.texture_upload(d, cube, faces[:2 * 2 * 8 * 6], 2 * 8, 1), rhi.device_error(d))
	testing.expect(t, !rhi.texture_upload(d, cube, faces[:SIDE * SIDE * 8 * 5], SIDE * 8), "the data of five faces does not fill a cube")
	out: [SIDE * SIDE * 8]u8
	testing.expect(t, rhi.texture_read(d, cube, out[:]), rhi.device_error(d))
	testing.expect_value(t, out[1], u8(0x3c))
	testing.expect(t, !rhi.texture_table_set(d, 0, cube), "the table holds 2D textures of one layer")
	rhi.texture_destroy(d, cube)

	array := rhi.texture_create(d, {width = SIDE, height = 2, layers = 3, format = .RGBA16_Unorm, usage = {.Sampled}, name = "array"})
	testing.expect(t, array != 0, rhi.device_error(d))
	layers: [SIDE * 2 * 8 * 3]u8
	testing.expect(t, rhi.texture_upload(d, array, layers[:], SIDE * 8), rhi.device_error(d))
	rhi.texture_destroy(d, array)
	testing.expect(t, rhi.texture_create(d, {width = SIDE, height = 2, layers = 6, cube = true, format = .RGBA8_Unorm, usage = {.Sampled}, name = "flat cube"}) == 0, "a cube has square faces")

	if rhi.device_info(d).features.texture_bc {
		hdr := rhi.texture_create(d, {width = SIDE, height = SIDE, layers = 6, cube = true, format = .BC6H_Ufloat, usage = {.Sampled}, name = "hdr cube"})
		testing.expect(t, hdr != 0, rhi.device_error(d))
		blocks: [16 * 6]u8
		for face in 0 ..< 6 {blocks[face * 16] = 0b00011}
		testing.expect(t, rhi.texture_upload(d, hdr, blocks[:], 16), rhi.device_error(d))
		rhi.texture_destroy(d, hdr)
	}
	expect_clean(t, d)
}

@(test)
rhi_timestamps_report_ordered_nanoseconds :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	buffer := rhi.buffer_create(d, {size = 1 << 20, usage = {.Storage, .Transfer_Dst}, name = "timestamps"})
	defer rhi.buffer_destroy(d, buffer)
	// Records frames until one collects the timings of a frame recorded with the wish asked.
	timings_of :: proc(t: ^testing.T, d: ^rhi.Device, buffer: rhi.Buffer, wanted: bool, idle: ^i64 = nil) -> []rhi.Gpu_Timing {
		rhi.timestamps_want(d, wanted)
		for _ in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT + 1 {
			cmd, ok := rhi.frame_begin(d, false)
			if !testing.expect(t, ok) {return nil}
			rhi.cmd_timestamp(cmd, "fill")
			rhi.cmd_fill_buffer(cmd, buffer, 0, 1 << 20, 7)
			rhi.cmd_timestamp(cmd, "again")
			rhi.cmd_fill_buffer(cmd, buffer, 0, 1 << 20, 9)
			rhi.cmd_timestamp(cmd, "end")
			testing.expect(t, rhi.frame_end(d, cmd))
		}
		rhi.device_wait_idle(d)
		if idle != nil {idle^ = time.duration_nanoseconds(time.tick_diff({}, time.tick_now()))}
		cmd, ok := rhi.frame_begin(d, false)
		if !testing.expect(t, ok) {return nil}
		testing.expect(t, rhi.frame_end(d, cmd))
		timings, frame, measured := rhi.frame_timings(d)
		// The last frame_begin collected the frame its slot submitted before it.
		testing.expect(t, measured, "the slot had submitted a frame")
		testing.expect_value(t, frame, rhi.frame_number(d) - 1 - rhi.MAX_FRAMES_IN_FLIGHT)
		return timings
	}
	now := time.duration_nanoseconds(time.tick_diff({}, time.tick_now()))
	frame := timings_of(t, d, buffer, false)
	if testing.expect_value(t, len(frame), 1) {
		testing.expect_value(t, frame[0].name, "frame")
		testing.expect(t, frame[0].end_ns >= frame[0].start_ns && frame[0].start_ns > now - i64(time.Second), "the frame is on the clock of time.tick_now")
	}
	if !d.info.features.timestamps {
		fmt.eprintln("rhi pass timestamps skipped: the device does not support them")
		expect_clean(t, d)
		return
	}
	idle: i64
	passes := timings_of(t, d, buffer, true, &idle)
	if testing.expect_value(t, len(passes), 2) {
		testing.expect_value(t, passes[0].name, "fill")
		testing.expect_value(t, passes[1].name, "again")
	}
	previous: i64
	for timing in passes {
		testing.expectf(t, timing.end_ns >= timing.start_ns, "%s: %d..%d", timing.name, timing.start_ns, timing.end_ns)
		testing.expectf(t, timing.start_ns >= previous, "%s starts at %d before the previous end %d", timing.name, timing.start_ns, previous)
		testing.expectf(t, timing.start_ns > now - i64(time.Second), "%s is on the clock of time.tick_now", timing.name)
		previous = timing.end_ns
		// Placed by when they were collected, they would end after the GPU went idle.
		if rhi.device_timestamps_calibrated(d) {testing.expectf(t, timing.end_ns <= idle, "%s ends at %d, after the GPU went idle at %d", timing.name, timing.end_ns, idle)}
	}
	rhi.timestamps_want(d, false)
	expect_clean(t, d)
}

// Frames submitted back to back overlap on the GPU, but each moment of it counts
// in one pass of one frame: the passes of the timed frames, in submission
// order, never overlap, so they sum to no more than the time the frames span.
@(test)
rhi_passes_of_back_to_back_frames_never_overlap :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	if !d.info.features.timestamps {return}
	SIZE :: 32 << 20
	buffers: [3]rhi.Buffer
	for &buffer in buffers {
		buffer = rhi.buffer_create(d, {size = SIZE, usage = {.Storage, .Transfer_Dst}, name = "overlap"})
	}
	defer for buffer in buffers {rhi.buffer_destroy(d, buffer)}
	rhi.timestamps_want(d, true)
	defer rhi.timestamps_want(d, false)
	FRAMES :: 12
	Pass :: struct {frame: u64, start, end: i64}
	passes: [dynamic]Pass
	defer delete(passes)
	collected: u64 = max(u64)
	collect :: proc(t: ^testing.T, d: ^rhi.Device, passes: ^[dynamic]Pass, collected: ^u64) {
		timings, frame, measured := rhi.frame_timings(d)
		if !measured || frame == collected^ {return}
		collected^ = frame
		for timing in timings {append(passes, Pass{frame, timing.start_ns, timing.end_ns})}
	}
	for i in 0 ..< FRAMES + rhi.MAX_FRAMES_IN_FLIGHT {
		cmd, ok := rhi.frame_begin(d, false)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		collect(t, d, &passes, &collected)
		// Independent work at the start of a frame may run while the frame before still does.
		for buffer, k in buffers {
			rhi.cmd_timestamp(cmd, "fill")
			rhi.cmd_fill_buffer(cmd, buffer, 0, SIZE, u8(i + k))
		}
		rhi.cmd_timestamp(cmd, "end")
		testing.expect(t, rhi.frame_end(d, cmd))
	}
	testing.expectf(t, len(passes) >= FRAMES * len(buffers), "%d passes collected", len(passes))
	for k in 1 ..< len(passes) {
		a, b := passes[k - 1], passes[k]
		testing.expectf(t, b.start >= a.end, "frame %d's pass starts %.3f ms before the one of frame %d ends", b.frame, f64(a.end - b.start) / 1e6, a.frame)
	}
	expect_clean(t, d)
}

@(test)
rhi_frame_waits_name_only_the_submission_collected_at_begin :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	first := rhi.frame_number(d)
	testing.expect_value(t, first, 0)
	for i in 0 ..< 2 * rhi.MAX_FRAMES_IN_FLIGHT {
		waits := rhi.Frame_Waits{slot_ns = -1, image_ns = -1, submission = 42, submitted = true}
		start := time.tick_now()
		cmd, ok := rhi.frame_begin(d, false, &waits)
		elapsed := time.duration_nanoseconds(time.tick_since(start))
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		if i < rhi.MAX_FRAMES_IN_FLIGHT {
			testing.expect_value(t, waits, rhi.Frame_Waits{})
		} else {
			testing.expect(t, waits.submitted)
			testing.expect_value(t, waits.submission, first + u64(i - rhi.MAX_FRAMES_IN_FLIGHT))
			testing.expect(t, waits.slot_ns >= 0 && waits.slot_ns <= elapsed)
			testing.expect_value(t, waits.image_ns, 0)
		}
		if !testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d)) {return}
	}
	expect_clean(t, d)
}

@(test)
rhi_takes_the_last_timings_once_without_advancing_a_frame :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	if !d.info.features.timestamps {return}
	first := rhi.frame_number(d)
	for _ in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT {
		cmd, ok := rhi.frame_begin(d, false)
		if !testing.expect(t, ok) {return}
		_, taken := rhi.frame_timings_take(d, first)
		testing.expect(t, !taken)
		testing.expect(t, rhi.frame_end(d, cmd))
	}
	end := rhi.frame_number(d)
	_, future := rhi.frame_timings_take(d, end)
	testing.expect(t, !future)
	for n in first ..< end {
		_, ok := rhi.frame_timings_take(d, n)
		testing.expect(t, ok)
		_, again := rhi.frame_timings_take(d, n)
		testing.expect(t, !again)
	}
	testing.expect_value(t, rhi.frame_number(d), end)
	waits: rhi.Frame_Waits
	cmd, ok := rhi.frame_begin(d, false, &waits)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, waits, rhi.Frame_Waits{})
	_, _, measured := rhi.frame_timings(d)
	testing.expect(t, !measured)
	testing.expect(t, rhi.frame_end(d, cmd))
	rhi.timestamps_want(d, true)
	defer rhi.timestamps_want(d, false)
	for extra in 0 ..< 2 {
		number := rhi.frame_number(d)
		list, began := rhi.frame_begin(d, false)
		if !testing.expect(t, began) {return}
		for _ in 0 ..< rhi.MAX_TIMESTAMPS + extra {rhi.cmd_timestamp(list, "boundary")}
		testing.expect(t, rhi.frame_end(d, list))
		_, valid := rhi.frame_timings_take(d, number)
		testing.expect_value(t, valid, extra == 0)
	}
	expect_clean(t, d)
}

// Each pass counts the commands it records and the frame counts them all, those
// before its first pass included; a bind of the pipeline already bound counts nothing.
@(test)
rhi_passes_count_the_commands_they_record :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	if !d.info.features.timestamps {
		fmt.eprintln("rhi pass commands skipped: the device does not support timestamps")
		return
	}
	fill := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = "fill"})
	triangle := rhi.pipeline_create_graphics(d, {
		vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("triangle.frag"),
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "triangle",
	})
	target := rhi.texture_create(d, {width = 16, height = 16, format = .RGBA8_Unorm, usage = {.Color_Target}, name = "target"})
	// Zeros: indirect draws and dispatches of nothing.
	arguments := rhi.buffer_create(d, {size = 256, usage = {.Storage, .Indirect, .Transfer_Dst}, memory = .GPU, name = "arguments"})
	indices := rhi.buffer_create(d, {size = 64, usage = {.Index, .Transfer_Dst}, memory = .GPU, name = "indices"})
	defer {
		rhi.pipeline_destroy(d, fill)
		rhi.pipeline_destroy(d, triangle)
		rhi.texture_destroy(d, target)
		rhi.buffer_destroy(d, arguments)
		rhi.buffer_destroy(d, indices)
	}
	if !testing.expect(t, fill != 0 && triangle != 0 && target != 0 && arguments != 0 && indices != 0, rhi.device_error(d)) {return}
	rhi.timestamps_want(d, true)
	defer rhi.timestamps_want(d, false)
	cmd, ok := rhi.frame_begin(d, false)
	if !testing.expect(t, ok, rhi.device_error(d)) {return}
	rhi.cmd_fill_buffer(cmd, arguments, 0, 256, 0)
	rhi.cmd_fill_buffer(cmd, indices, 0, 64, 0)
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	params := Params{}
	rhi.cmd_bind_pipeline(cmd, fill)
	rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
	rhi.cmd_bind_buffer(cmd, 1, arguments)
	rhi.cmd_bind_buffer(cmd, 2, arguments)
	rhi.cmd_dispatch(cmd, 1)
	rhi.cmd_timestamp(cmd, "compute")
	rhi.cmd_bind_pipeline(cmd, fill)
	rhi.cmd_dispatch(cmd, 1)
	rhi.cmd_dispatch(cmd, 2)
	rhi.cmd_dispatch_indirect(cmd, arguments, 0)
	rhi.cmd_timestamp(cmd, "draw")
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "draws"}
	pass.colors[0] = {texture = target, load = .Clear, store = .Store}
	rhi.cmd_begin_render_pass(cmd, &pass)
	rhi.cmd_bind_pipeline(cmd, triangle)
	rhi.cmd_bind_buffer(cmd, 0, arguments)
	rhi.cmd_bind_index_buffer(cmd, indices)
	rhi.cmd_draw(cmd, 3)
	rhi.cmd_draw_indexed(cmd, 3)
	rhi.cmd_draw_indirect(cmd, arguments, 0, 3)
	rhi.cmd_draw_indexed_indirect(cmd, arguments, 0, 2)
	rhi.cmd_end_render_pass(cmd)
	rhi.cmd_timestamp(cmd, "end")
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	counted := rhi.frame_number(d) - 1
	rhi.device_wait_idle(d)
	// The slot of the frame collects it when a frame begins in it again.
	timings: []rhi.Gpu_Timing
	for _ in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT {
		cmd, ok = rhi.frame_begin(d, false)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		frame: u64
		measured: bool
		if timings, frame, measured = rhi.frame_timings(d); measured && frame == counted {break}
	}
	_, frame, measured := rhi.frame_timings(d)
	if !testing.expectf(t, measured && frame == counted, "the frame recorded was collected: %d of %d, measured %v", frame, counted, measured) {return}
	// Metal opens an encoder at each timed pass: "compute" one for its
	// dispatches, "draw" one for its render pass. Vulkan has none.
	encoders := u32(1) if rhi.device_info(d).backend == .Metal else 0
	want := []struct {name: string, commands: rhi.Pass_Commands} {
		{"compute", {dispatches = 2, indirect_dispatches = 1, encoders = encoders}},
		{"draw", {draws = 2, indirect_draws = 2, indirect_records = 5, pipeline_binds = 1, render_passes = 1, encoders = encoders}},
	}
	// The three dispatches write the same buffer. Vulkan needs explicit
	// dependencies. The serial Metal encoder already orders those writes.
	if testing.expect_value(t, len(timings), len(want)) {
		for w, i in want {
			testing.expect_value(t, timings[i].name, w.name)
			commands := timings[i].commands
			commands.barriers = 0
			testing.expect_value(t, commands, w.commands)
		}
		if rhi.device_info(d).backend == .Metal {
			testing.expect_value(t, timings[0].commands.barriers, u32(0))
		} else {
			testing.expectf(t, timings[0].commands.barriers >= 2, "compute: %d barriers", timings[0].commands.barriers)
		}
	}
	// The fills and the first dispatch, before the first pass, open theirs too.
	frame_commands := rhi.frame_commands(d)
	if rhi.device_info(d).backend == .Metal {testing.expect_value(t, frame_commands.barriers, u32(0))}
	testing.expectf(t, frame_commands.encoders >= 3 * encoders, "the frame opened %d encoders", frame_commands.encoders)
	frame_commands.barriers, frame_commands.encoders = 0, 0
	testing.expect_value(t, frame_commands, rhi.Pass_Commands{draws = 2, indirect_draws = 2, indirect_records = 5, dispatches = 3, indirect_dispatches = 1, pipeline_binds = 2, render_passes = 1})
	expect_clean(t, d)
}

// A pass says what the pipelines bound in it ask of a core: Metal the most
// threads a group of its compute pipeline may run, Vulkan with
// pipeline_statistics the registers the driver gave a thread, where it has them.
@(test)
rhi_passes_say_what_their_pipelines_ask_of_a_core :: proc(t: ^testing.T) {
	d, message := rhi.device_create({app_name = "mirai rhi pressure", validation = true, pipeline_statistics = true, upload_bytes_per_frame = 1 << 16})
	if d == nil {
		if rhi.gpu_skip_allowed() {fmt.eprintln("rhi pressure skipped:", message)} else {testing.expectf(t, false, "no device: %s", message)}
		return
	}
	defer rhi.device_destroy(d)
	info := rhi.device_info(d)
	if !info.features.timestamps {fmt.eprintln("rhi pressure skipped: the device does not support timestamps"); return}
	fill := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = "fill"})
	arguments := rhi.buffer_create(d, {size = 256, usage = {.Storage, .Transfer_Dst}, memory = .GPU, name = "arguments"})
	defer {rhi.pipeline_destroy(d, fill); rhi.buffer_destroy(d, arguments)}
	if !testing.expect(t, fill != 0 && arguments != 0, rhi.device_error(d)) {return}
	rhi.timestamps_want(d, true)
	cmd, ok := rhi.frame_begin(d, false)
	if !testing.expect(t, ok, rhi.device_error(d)) {return}
	rhi.cmd_timestamp(cmd, "fill")
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	params := Params{}
	rhi.cmd_bind_pipeline(cmd, fill)
	rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
	rhi.cmd_bind_buffer(cmd, 1, arguments)
	rhi.cmd_bind_buffer(cmd, 2, arguments)
	rhi.cmd_dispatch(cmd, 1)
	rhi.cmd_timestamp(cmd, "empty")
	rhi.cmd_timestamp(cmd, "end")
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	timings, taken := rhi.frame_timings_take(d, rhi.frame_number(d) - 1)
	if !testing.expect(t, taken && len(timings) == 2, "the frame gives back its two passes") {return}
	testing.expect_value(t, timings[1].pressure, rhi.Pipeline_Pressure{})
	pressure := timings[0].pressure
	switch {
	case info.backend == .Metal:
		testing.expectf(t, pressure.threads >= 64 && pressure.threads <= 1024, "Metal: %v", pressure)
	case info.features.pipeline_statistics:
		testing.expectf(t, pressure.registers > 0 && pressure.registers <= 255, "Vulkan with statistics: %v", pressure)
	case:
		testing.expect_value(t, pressure, rhi.Pipeline_Pressure{})
	}
	expect_clean(t, d)
}

// An allocator that serves `remaining` requests of its owner and refuses the rest.
@(private="file")
Memory_Limit :: struct {owner:runtime.Allocator,remaining:int}

@(private="file")
memory_limit_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    limit:=(^Memory_Limit)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
        if limit.remaining<=0 {return nil,.Out_Of_Memory}
        limit.remaining-=1
    }
    return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// What a device asks its allocator for, to be created and to grow its texture
// table, with the memory ending at each request in turn: the call is refused
// with a message that says so and leaves a device that works, and with memory
// enough it goes through.
@(test)
rhi_device_without_memory_is_refused_and_keeps_its_texture_table :: proc(t:^testing.T) {
    shared_device.hold(t)
    limit:=Memory_Limit{owner=context.allocator,remaining=max(int)}
    limited:=runtime.Allocator{memory_limit_proc,&limit}
    desc:=rhi.Device_Desc{app_name="mirai rhi memory tests",validation=true,upload_bytes_per_frame=1<<20,capacities={buffers=16,textures=16,samplers=4,pipelines=4,accels=4,deletions=16},allocator=limited}
    d:^rhi.Device
    defer if d!=nil {rhi.device_destroy(d)}
    texture:rhi.Texture
    Step :: enum {Create,Table}
    for step in Step {
        done,refused:=false,false
        for served in 0..<96 {
            message:string
            limit.remaining=served
            switch step {
            case .Create:
                d,message=rhi.device_create(desc)
                done=d!=nil
            case .Table:
                done=rhi.texture_table_set(d,rhi.TEXTURE_TABLE_FIRST,texture)
                message=rhi.device_error(d)
            }
            limit.remaining=max(int)
            if done {break}
            if !strings.contains(message,"out of memory") {
                // Another refusal than the one of the allocator: there is no device to test with.
                if step==.Create && rhi.gpu_skip_allowed() {fmt.eprintln("rhi tests skipped:",message)} else {testing.expectf(t,false,"%v with %d requests served: %s",step,served,message)}
                return
            }
            refused=true
            if step==.Table {testing.expectf(t,rhi.texture_table_set(d,0,texture),"the table of before takes an entry with %d requests served: %s",served,rhi.device_error(d))}
        }
        if !testing.expectf(t,done && refused,"%v: refused without memory, and with it it goes through",step) {return}
        if step==.Create {
            texture=rhi.texture_create(d,{width=1,height=1,format=.RGBA8_Unorm,usage={.Sampled},name="entry"})
            white:=[4]u8{255,255,255,255}
            if !testing.expect(t,texture!=0 && rhi.texture_upload_levels(d,texture,{white[:]}),rhi.device_error(d)) {return}
            if !testing.expect(t,rhi.texture_table_limit(d)>rhi.TEXTURE_TABLE_FIRST,"the device holds a table that grows") {return}
        }
    }
    testing.expect_value(t,rhi.device_validation_errors(d),0)
}

// Textures of a heap whose ranges overlap share its memory in turn: the
// first access to one after the other finds its texels undefined and waits
// for every access to the other, so what a pass read of one is what it held,
// whatever the other is drawn with after it. A texture of a heap holds no
// memory of its own and the heap counts once in the memory of the device; a
// range past the heap is refused.
@(test)
rhi_textures_of_a_heap_share_its_memory_in_turn :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	SIZE :: 64
	desc := rhi.Texture_Desc{width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}}
	bytes, align := rhi.texture_placement(d, desc)
	testing.expectf(t, bytes >= SIZE * SIZE * 4 && align > 0, "%d bytes aligned to %d", bytes, align)
	heap := rhi.heap_create(d, {size = bytes, name = "aliased targets"})
	if !testing.expect(t, heap != 0, rhi.device_error(d)) {return}
	placed := desc
	placed.heap = heap
	placed.name = "aliased a"
	a := rhi.texture_create(d, placed)
	placed.name = "aliased b"
	b := rhi.texture_create(d, placed)
	copies: [2]rhi.Texture
	for &copy in copies {copy = rhi.texture_create(d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Sampled}, name = "aliased copy"})}
	if !testing.expect(t, a != 0 && b != 0 && copies[0] != 0 && copies[1] != 0, rhi.device_error(d)) {return}
	testing.expect_value(t, rhi.texture_bytes(d, a), u64(0))
	testing.expect(t, rhi.heap_size(d, heap) >= bytes)
	report, reported := rhi.device_memory_report(d, make([]rhi.Memory_Group, 64, context.temp_allocator))
	testing.expect(t, reported)
	heaps, alone := 0, 0
	for group in report.groups[:min(report.group_count, len(report.groups))] {
		if group.name == "aliased targets" {heaps += 1; testing.expect_value(t, group.bytes, rhi.heap_size(d, heap))}
		if strings.has_prefix(group.name, "aliased ") && group.name != "aliased targets" && group.name != "aliased copy" {alone += 1}
	}
	testing.expect(t, heaps == 1 && alone == 0, "the heap counts once, and its textures not at all")
	cleared := [2][4]f32{{1, 0, 0, 1}, {0, 1, 0, 1}}
	for round in 0 ..< 3 {
		// In one frame each texture is drawn and copied out, the other after it.
		cmd, ok := rhi.frame_begin(d)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		for texture, i in ([2]rhi.Texture{a, b}) {
			pass := rhi.Render_Pass_Desc{color_count = 1, name = "aliased clear"}
			pass.colors[0] = {texture = texture, load = .Clear, store = .Store, clear = cleared[(i + round) % 2]}
			rhi.cmd_begin_render_pass(cmd, &pass)
			rhi.cmd_end_render_pass(cmd)
			rhi.cmd_copy_texture(cmd, texture, copies[i])
			rhi.cmd_barrier_texture(cmd, copies[i], .Shader_Read)
		}
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
		rhi.device_wait_idle(d)
		for copy, i in copies {
			seen: [SIZE * SIZE * 4]u8
			testing.expect(t, rhi.texture_read(d, copy, seen[:]), rhi.device_error(d))
			color := cleared[(i + round) % 2]
			at := (SIZE / 2 * SIZE + SIZE / 2) * 4
			testing.expectf(t, seen[at] == u8(color.r * 255) && seen[at + 1] == u8(color.g * 255), "round %d: texture %d held what it was drawn with: %v", round, i, seen[at:at + 4])
		}
	}
	past := placed
	past.name, past.offset = "aliased past", align
	testing.expect(t, rhi.texture_create(d, past) == 0 && strings.contains(rhi.device_error(d), "go past"), rhi.device_error(d))
	for texture in ([]rhi.Texture{a, b, copies[0], copies[1]}) {rhi.texture_destroy(d, texture)}
	rhi.heap_destroy(d, heap)
	expect_clean(t, d)
}

// With no copies, timing marks or render passes between kernels, two
// atomic updates supply the dispatch width. Every link reads the last one
// before the next alias of the same heap range overwrites it.
@(test)
rhi_indirect_dispatches_hand_a_heap_range_back_and_forth :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	W, H :: 16, 8
	desc := rhi.Texture_Desc{width = W, height = H, format = .RGBA16_Float, usage = {.Storage, .Sampled, .Transfer_Src}}
	bytes, _ := rhi.texture_placement(d, desc)
	heap := rhi.heap_create(d, {size = bytes, name = "compute aliases"})
	if !testing.expect(t, heap != 0, rhi.device_error(d)) {return}
	defer rhi.heap_destroy(d, heap)
	seed := rhi.texture_create(d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Sampled}})
	point := rhi.sampler_create(d, {filter = .Nearest})
	image := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("image.comp")})
	count := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("dispatch_count.comp")})
	args := rhi.buffer_create(d, {size = 16, usage = {.Storage, .Indirect}, memory = .GPU})
	defer {
		rhi.buffer_destroy(d, args)
		rhi.pipeline_destroy(d, count)
		rhi.pipeline_destroy(d, image)
		rhi.sampler_destroy(d, point)
		rhi.texture_destroy(d, seed)
	}
	if !testing.expect(t, seed != 0 && point != 0 && image != 0 && count != 0 && args != 0, rhi.device_error(d)) {return}
	results: [3]rhi.Texture
	defer for texture in results {rhi.texture_destroy(d, texture)}
	for &texture in results {
		texture = rhi.texture_create(d, desc)
		if !testing.expect(t, texture != 0, rhi.device_error(d)) {return}
	}
	desc.heap = heap
	a, b := rhi.texture_create(d, desc), rhi.texture_create(d, desc)
	defer rhi.texture_destroy(d, a)
	defer rhi.texture_destroy(d, b)
	if !testing.expect(t, a != 0 && b != 0, rhi.device_error(d)) {return}
	pixels: [W * H * 4]u8
	for i in 0 ..< W * H {pixels[4 * i] = 255}
	input := [4]u32{0, 1, 1, 0xfeed}
	if !testing.expect(t, rhi.texture_upload(d, seed, pixels[:], W * 4) && rhi.buffer_upload_slice(d, args, 0, input[:]), rhi.device_error(d)) {return}
	cmd, ok := rhi.frame_begin(d)
	if !testing.expect(t, ok, rhi.device_error(d)) {return}
	rhi.cmd_bind_pipeline(cmd, count)
	rhi.cmd_bind_buffer(cmd, 0, args, atomic = true)
	rhi.cmd_dispatch(cmd, 1)
	rhi.cmd_dispatch(cmd, 1)
	rhi.cmd_bind_pipeline(cmd, image)
	rhi.cmd_bind_sampler(cmd, 1, point)
	source := seed
	for alias, i in ([3]rhi.Texture{a, b, a}) {
		for target in ([2]rhi.Texture{alias, results[i]}) {
			rhi.cmd_bind_texture(cmd, IMAGE_SOURCE_SLOT, source)
			rhi.cmd_bind_texture(cmd, 2, target)
			rhi.cmd_dispatch_indirect(cmd, args, 0)
			source = target
		}
	}
	if !testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d)) {return}
	rhi.device_wait_idle(d)
	words: [4]u32
	testing.expect(t, rhi.buffer_read_slice(d, args, 0, words[:]), rhi.device_error(d))
	testing.expect_value(t, words, [4]u32{2, 1, 1, 0xfeed})
	want := f32(1)
	for texture, i in results {
		got: [W * H][4]u16
		if !testing.expect(t, rhi.texture_read(d, texture, mem.slice_to_bytes(got[:])), rhi.device_error(d)) {return}
		// image.comp doubles the source once into the alias and once out.
		want *= 4
		for pixel, p in got {
			if !testing.expectf(t, half_to_f32(pixel.r) == want, "link %d pixel %d gave %f, want %f", i, p, half_to_f32(pixel.r), want) {break}
		}
	}
	expect_clean(t, d)
}

// Independent encoders overlap on the GPU: the draw and the short spin end
// before the long spin marked ahead of them. No pass lasts a negative time,
// the passes follow one another, the work that runs after the long spin (it
// reads what it wrote) has a length of its own, a mark without work lasts
// nothing, and the passes sum to the time the GPU was busy.
@(test)
rhi_overlapping_passes_split_the_frame_without_overlap :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	if !d.info.features.timestamps {
		fmt.eprintln("rhi overlapping passes skipped: the device does not support timestamps")
		return
	}
	COUNT :: 64 * 1024
	spin := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("spin.comp"), name = "spin"})
	triangle := rhi.pipeline_create_graphics(d, {
		vertex = rhi.test_shader("triangle.vert"), fragment = rhi.test_shader("triangle.frag"),
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "triangle",
	})
	long := rhi.buffer_create(d, {size = 4 * COUNT, usage = {.Storage}, memory = .GPU, name = "long"})
	short := rhi.buffer_create(d, {size = 4 * COUNT, usage = {.Storage}, memory = .GPU, name = "short"})
	target := rhi.texture_create(d, {width = 64, height = 64, format = .RGBA8_Unorm, usage = {.Color_Target}, name = "target"})
	defer {
		rhi.pipeline_destroy(d, spin)
		rhi.pipeline_destroy(d, triangle)
		rhi.buffer_destroy(d, long)
		rhi.buffer_destroy(d, short)
		rhi.texture_destroy(d, target)
	}
	if !testing.expect(t, spin != 0 && triangle != 0 && long != 0 && short != 0 && target != 0, rhi.device_error(d)) {return}
	Params :: struct {count, rounds, pad0, pad1: u32}
	rhi.timestamps_want(d, true)
	defer rhi.timestamps_want(d, false)
	timings: []rhi.Gpu_Timing
	for frame in 0 ..< 3 * rhi.MAX_FRAMES_IN_FLIGHT {
		cmd, ok := rhi.frame_begin(d, false)
		if !testing.expect(t, ok, rhi.device_error(d)) {return}
		if frame >= rhi.MAX_FRAMES_IN_FLIGHT {
			if got, _, measured := rhi.frame_timings(d); measured {timings = got}
		}
		rhi.cmd_timestamp(cmd, "long")
		params := Params{count = COUNT, rounds = 1 << 13}
		rhi.cmd_bind_pipeline(cmd, spin)
		rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
		rhi.cmd_bind_buffer(cmd, 1, long)
		rhi.cmd_dispatch(cmd, COUNT / 64)
		rhi.cmd_timestamp(cmd, "draw")
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "draw"}
		pass.colors[0] = {texture = target, load = .Clear, store = .Store}
		rhi.cmd_begin_render_pass(cmd, &pass)
		rhi.cmd_bind_pipeline(cmd, triangle)
		rhi.cmd_draw(cmd, 3)
		rhi.cmd_end_render_pass(cmd)
		rhi.cmd_timestamp(cmd, "short")
		params.rounds = 1
		rhi.cmd_bind_pipeline(cmd, spin)
		rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
		rhi.cmd_bind_buffer(cmd, 1, short)
		rhi.cmd_dispatch(cmd, COUNT / 64)
		rhi.cmd_timestamp(cmd, "after")
		params.rounds = 1 << 11
		rhi.cmd_bind_pipeline(cmd, spin)
		rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
		rhi.cmd_bind_buffer(cmd, 1, long)
		rhi.cmd_dispatch(cmd, COUNT / 64)
		rhi.cmd_timestamp(cmd, "empty")
		rhi.cmd_timestamp(cmd, "end")
		testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	}
	rhi.device_wait_idle(d)
	if !testing.expect_value(t, len(timings), 5) {return}
	names := [5]string{"long", "draw", "short", "after", "empty"}
	total: f64
	for timing, i in timings {
		testing.expect_value(t, timing.name, names[i])
		testing.expectf(t, timing.ms >= 0, "%s lasts %.4f ms", timing.name, timing.ms)
		testing.expectf(t, timing.end_ns >= timing.start_ns, "%s ends at %d before it starts at %d", timing.name, timing.end_ns, timing.start_ns)
		if i > 0 {testing.expectf(t, timing.start_ns >= timings[i - 1].end_ns, "%s starts at %d before %s ends at %d", timing.name, timing.start_ns, timings[i - 1].name, timings[i - 1].end_ns)}
		total += f64(timing.ms)
	}
	testing.expect_value(t, timings[4].ms, 0)
	testing.expectf(t, timings[0].ms > timings[3].ms && timings[3].ms > 0, "the long spin lasts %.4f ms, the one after it %.4f ms", timings[0].ms, timings[3].ms)
	span := f64(timings[4].end_ns - timings[0].start_ns) / 1e6
	testing.expectf(t, abs(total - span) < 0.001, "the passes sum to %.4f ms, not the %.4f ms the busy GPU spans", total, span)
	expect_clean(t, d)
}

// One source is reused as soon as the levels are accepted. Destroying a
// texture or rejecting another must leave the other copies intact.
@(test)
rhi_small_textures_share_staging_until_the_next_list :: proc(t: ^testing.T) {
	d := test_device(t)
	if d == nil {return}
	defer rhi.device_destroy(d)
	textures: [81]rhi.Texture
	pixels: [129 * 129 * 4]u8
	desc := rhi.Texture_Desc{width = 129, height = 129, format = .RGBA8_Unorm, usage = {.Sampled}}
	start: u64
	when rhi.SHADER_FORMAT == .Spirv {start = d.timeline_value}
	for &texture, i in textures {
		texture = rhi.texture_create(d, desc)
		for &p, j in pixels {p = u8(i + j)}
		if !testing.expect(t, rhi.texture_upload_levels(d, texture, {pixels[:]}), rhi.device_error(d)) {return}
		testing.expect(t, rhi.texture_table_set(d, u32(i), texture), rhi.device_error(d))
		if i == 1 {
			testing.expect(t, !rhi.texture_upload_levels(d, texture, {pixels[1:]}))
			testing.expect(t, !rhi.texture_upload_levels(d, texture, {}))
			rhi.texture_destroy(d, texture)
			testing.expect(t, !rhi.texture_upload_levels(d, texture, {pixels[:]}))
		}
	}
	testing.expect(t, rhi.device_wait_idle(d), rhi.device_error(d))
	when rhi.SHADER_FORMAT == .Spirv {
		// Three aligned copies fit in the initial 256 KiB of each slot.
		testing.expect_value(t, d.timeline_value - start, u64(27))
	}
	for texture, i in textures {
		if i == 1 {continue}
		if !testing.expect(t, rhi.texture_read(d, texture, pixels[:]), rhi.device_error(d)) {return}
		for p, j in pixels {
			if p != u8(i + j) {testing.expectf(t, false, "texture %d byte %d changed", i, j); break}
		}
		rhi.texture_destroy(d, texture)
	}
	expect_clean(t, d)
}

@(test)
rhi_texture_batch_ends_before_a_consumer_even_on_loss :: proc(t: ^testing.T) {
	when rhi.SHADER_FORMAT == .Spirv {
		d := test_device(t)
		if d == nil {return}
		defer rhi.device_destroy(d)
		tex := rhi.texture_create(d, {width = 1, height = 1, format = .RGBA8_Unorm, usage = {.Sampled}})
		data := [4]u8{1, 2, 3, 4}
		before := d.timeline_value
		for i in 0..<33 {
			testing.expect(t, rhi.texture_upload_levels(d, tex, {data[:]}), rhi.device_error(d))
		}
		testing.expect_value(t, d.timeline_value - before, u64(1))
		rhi.device_lose(d)
		_, began := rhi.frame_begin(d)
		testing.expect(t, !began)
		failure, _ := rhi.device_failure(d)
		testing.expect_value(t, failure, rhi.Device_Failure.Lost)
		testing.expect(t, !rhi.texture_upload_levels(d, tex, {data[:]}))
		testing.expect(t, !rhi.device_wait_idle(d))
		rhi.texture_destroy(d, tex)
		expect_clean(t, d)
	}
}
