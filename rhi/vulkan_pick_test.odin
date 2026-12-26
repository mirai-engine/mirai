#+build linux, windows
package rhi

import "core:testing"
import vk "vendor:vulkan"

// With a window, a device is chosen only through a graphics+compute queue
// family that presents to its surface, even against a better type or the
// preferred name; without one the type and the name decide.
@(test)
vk_pick_chooses_a_device_that_presents_to_the_window :: proc(t: ^testing.T) {
	both := vk.QueueFamilyProperties{queueFlags = {.GRAPHICS, .COMPUTE, .TRANSFER}}
	compute := vk.QueueFamilyProperties{queueFlags = {.COMPUTE}}
	Device :: struct {type: vk.PhysicalDeviceType, name: string, families: []vk.QueueFamilyProperties, presents: []b32}
	discrete := Device{.DISCRETE_GPU, "Discrete RTX", {both, compute}, {false, true}}
	integrated := Device{.INTEGRATED_GPU, "Integrated Xe", {compute, both}, {true, true}}
	silent := Device{.INTEGRATED_GPU, "Integrated Xe", {compute, both}, {true, false}}
	presenting := Device{.DISCRETE_GPU, "Discrete RTX", {both}, {true}}
	Case :: struct {name: string, window: bool, preferred: string, devices: []Device, chosen: int}
	cases := []Case {
		{"without a window the discrete one", false, "", {integrated, discrete}, 1},
		{"with a window the one that presents", true, "", {discrete, integrated}, 1},
		{"the preferred name that cannot present is passed over", true, "rtx", {discrete, integrated}, 1},
		{"of two that present the discrete one", true, "", {integrated, presenting}, 1},
		{"of two that present the preferred name", true, "xe", {presenting, integrated}, 1},
		{"a family that presents without graphics does not count", true, "", {silent, discrete}, -1},
		{"without a window the preferred name wins", false, "xe", {discrete, integrated}, 1},
	}
	for c in cases {
		candidates := make([]Vk_Candidate, len(c.devices), context.temp_allocator)
		for device, i in c.devices {
			candidates[i] = {type = device.type, name = device.name, family = vk_queue_family(device.families, device.presents if c.window else nil)}
		}
		chosen := vk_pick(candidates, c.preferred)
		testing.expectf(t, chosen == c.chosen, "%s: device %d chosen, not %d", c.name, chosen, c.chosen)
		if chosen >= 0 && c.window {testing.expect(t, bool(c.devices[chosen].presents[candidates[chosen].family]), c.name)}
	}
	testing.expect_value(t, vk_queue_family({}, nil), -1)
	testing.expect_value(t, vk_queue_family({both, both}, {false}), -1)
}

// A device reads quads in compute only with all three; without them it still
// runs, its pipelines kept apart from those of the code as it is.
@(test)
vk_compute_quads_need_linear_groups_and_subgroup_quads :: proc(t: ^testing.T) {
	quads := vk.PhysicalDeviceSubgroupProperties{supportedStages = {.COMPUTE, .FRAGMENT}, supportedOperations = {.BASIC, .QUAD}}
	Case :: struct {name: string, linear: bool, subgroup: vk.PhysicalDeviceSubgroupProperties, supported: bool}
	for c in ([]Case{
		{"all", true, quads, true},
		{"without linear derivative groups", false, quads, false},
		{"without quad operations", true, {supportedStages = {.COMPUTE}, supportedOperations = {.BASIC}}, false},
		{"quads in fragments alone", true, {supportedStages = {.FRAGMENT}, supportedOperations = {.QUAD}}, false},
	}) {
		testing.expectf(t, vk_compute_quads(c.linear, c.subgroup) == c.supported, c.name)
	}
	keys: [4]u64
	d := new(Device, context.temp_allocator)
	for &key, i in keys {
		d.info.features.fp16, d.info.features.compute_quads = i & 1 != 0, i & 2 != 0
		key = vk_pipeline_key(d, 7)
		for before in keys[:i] {testing.expect(t, key != before)}
	}
	testing.expect_value(t, keys[3], 7)
}
