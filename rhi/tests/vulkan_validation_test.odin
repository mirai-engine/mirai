#+build linux, windows
package rhi_tests

import "core:fmt"
import "core:testing"
import "core:strings"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import vk "vendor:vulkan"

// Meta-test: proves the validation setup sees hazards on descriptor accesses
// (syncval_shader_accesses_heuristic), so "zero validation errors" in the
// other GPU tests is meaningful. The tracker state is cleared on purpose to
// drop the barrier between a compute write and a dependent compute read.
@(test)
rhi_validation_detects_a_missing_barrier :: proc(t: ^testing.T) {
	d := shared_device.create_or_skip(t, {on_message = rhi.message_print, app_name = "mirai validation meta test", validation = true, upload_bytes_per_frame = 1 << 20})
	if d == nil {return}
	defer rhi.device_destroy(d)
	if !d.info.features.validation {return} // no validation layer installed
	COUNT :: 256
	a := rhi.buffer_create(d, {size = COUNT * 4, usage = {.Storage}, name = "a"})
	b := rhi.buffer_create(d, {size = COUNT * 4, usage = {.Storage}, name = "b"})
	c := rhi.buffer_create(d, {size = COUNT * 4, usage = {.Storage}, name = "c"})
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("fill.comp"), name = "fill"})
	Params :: struct {count: u32, scale, offset: f32, pad: u32}
	params := Params{count = COUNT, scale = 1, offset = 1}
	cmd, ok := rhi.frame_begin(d)
	testing.expect(t, ok)
	if !ok {return}
	rhi.cmd_bind_pipeline(cmd, pipeline)
	rhi.cmd_set_constants(cmd, 0, &params, size_of(params))
	rhi.cmd_bind_buffer(cmd, 1, a)
	rhi.cmd_bind_buffer(cmd, 2, b)
	rhi.cmd_dispatch(cmd, COUNT / 64)
	rhi.pool_get(&d.buffers, base.Handle(b)).hazard = {} // simulate a tracker bug
	rhi.cmd_bind_buffer(cmd, 1, b)
	rhi.cmd_bind_buffer(cmd, 2, c)
	rhi.cmd_dispatch(cmd, COUNT / 64)
	rhi.frame_end(d, cmd)
	rhi.device_wait_idle(d)
	testing.expect(t, rhi.device_validation_errors(d) > 0, "synchronization validation must report the read-after-write hazard")
	// Expected errors are consumed so the device teardown stays quiet.
	d.validation_errors = 0
	rhi.pipeline_destroy(d, pipeline)
	rhi.buffer_destroy(d, a)
	rhi.buffer_destroy(d, b)
	rhi.buffer_destroy(d, c)
}


// An accepted texture may already be named by a table entry. A failure
// after recording cannot leave that entry visible to later command lists.
@(test)
rhi_a_refused_texture_submission_stops_consumers :: proc(t: ^testing.T) {
	Step :: enum {End, Reset, Submit}
	for step in Step {
		d := shared_device.create_or_skip(t, {validation = true, upload_bytes_per_frame = 1 << 20})
		if d == nil {return}
		defer rhi.device_destroy(d)
		pixel := [4]u8{1, 2, 3, 4}
		tex := rhi.texture_create(d, {width = 1, height = 1, format = .RGBA8_Unorm, usage = {.Sampled}})
		if !testing.expect(t, rhi.texture_upload_levels(d, tex, {pixel[:]})) {return}
		testing.expect(t, rhi.texture_table_set(d, 0, tex), rhi.device_error(d))
		before := d.timeline_value
		switch step {
		case .End:
			d.dvk.EndCommandBuffer = proc "system" (cmd: vk.CommandBuffer) -> vk.Result {
				return .ERROR_OUT_OF_HOST_MEMORY
			}
		case .Reset:
			d.dvk.ResetFences = proc "system" (device: vk.Device, count: u32, fences: [^]vk.Fence) -> vk.Result {
				return .ERROR_OUT_OF_HOST_MEMORY
			}
		case .Submit:
			d.dvk.QueueSubmit2 = proc "system" (queue: vk.Queue, count: u32, info: [^]vk.SubmitInfo2, fence: vk.Fence) -> vk.Result {
				return .ERROR_OUT_OF_HOST_MEMORY
			}
		}
		testing.expect(t, !rhi.device_wait_idle(d))
		failure, reason := rhi.device_failure(d)
		testing.expectf(t, failure == .Submission && strings.contains(reason, "OUT_OF_HOST_MEMORY"), "%v: %v %s", step, failure, reason)
		testing.expect(t, !d.immediate_open && d.texture_batch.count == 0)
		testing.expect_value(t, d.timeline_value, before)
		testing.expect(t, rhi.immediate_begin(d) == nil)
		_, began := rhi.frame_begin(d)
		testing.expect(t, !began)
		rhi.texture_destroy(d, tex)
		testing.expect_value(t, rhi.device_validation_errors(d), 0)
	}
}
