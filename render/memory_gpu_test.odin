package mirai_render

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:rhi"

// What the renderer asks its allocator for beside a resource of the device,
// with the memory ending at each request in turn: the call is refused, says
// so and leaves what it had; with memory enough it goes through.
@(test)
gpu_renderer_tables_without_memory_are_refused_and_keep_what_they_had :: proc(t: ^testing.T) {
	limit := Memory_Limit{owner = context.allocator, remaining = max(int)}
	limited := runtime.Allocator{memory_limit_proc, &limit}
	f: Fixture
	if !skin_fixture(t, &f, false, limited) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	Call :: enum {Textures, Readback}
	for call in Call {
		state := &r.textures
		held := len(state.textures)
		// The first handle past the room the table has: taking it grows every list of the textures.
		index := cap(state.textures)
		done, refused := false, false
		for served in 0 ..< 16 {
			r.error = ""
			limit.remaining = served
			switch call {
			case .Textures:
				done = textures_room(r, index, "probe")
			case .Readback:
				done = extension_readback(r, 1, {name = "probe", size = 64}) != nil
			}
			limit.remaining = max(int)
			if done {break}
			refused = true
			testing.expectf(t, strings.contains(r.error, "out of memory"), "%v with %d requests served says: %s", call, served, r.error)
			testing.expectf(t, held == len(state.textures) && held == len(state.keys) && held == len(state.sizes) && held == len(state.stored) && held == len(state.partial) && held == len(state.residency.streams),
				"%v with %d requests served leaves the lists of the textures as long as they were", call, served)
		}
		testing.expectf(t, done && refused, "%v: refused without memory, and with it it goes through", call)
		if call == .Textures {
			testing.expect(t, len(state.textures) == index + 1 && len(state.residency.streams) == index + 1, "every list holds the handle that was made room for")
		}
	}
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// The targets of a view that live within one stage of its frame (targets.odin)
// take ranges of one heap, which holds the stage that needs most rather than
// the sum of them, and none holds memory of its own: at 1440x900 with the
// direct light at full resolution the heap holds less than half of what the
// targets would alone. Frames that run the direct light, the contact
// occlusion and the effects of the stack on it stay clean.
@(test)
gpu_transient_targets_only_share_bytes_outside_their_lifetimes :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	settings.direct_half_resolution, settings.gi_enabled = false, true
	f: Fixture
	if !fixture_init(t, &f, 1440, 900, settings) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	corners := [4]Vec3{{-10, 0, -10}, {10, 0, -10}, {10, 0, 10}, {-10, 0, 10}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, color = {1, 1, 1}}}
	floor, _ := mesh_add(r, vertices[:], {0, 2, 1, 0, 3, 2})
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
	lights := []Light_Desc{{position = {0, 3, 0}, color = {1, 1, 1}, intensity = 20, range = 10}}
	testing.expect(t, scene_given(r, {{object_id = 1, mesh = floor, transform = Mat4(1), tint = {1, 1, 1}}}, lights, sun, {sky = {0.2, 0.3, 0.5}}), r.error)
	camera := Camera{position = {0, 2, 4}, forward = {0, -2, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(device)
	targets := &r.targets
	if !testing.expect(t, targets.transient > 0, "the view has its transient targets") {return}
	entry := &r.transients[targets.transient - 1]
	alone: u64
	testing.expect(t, targets.visibility != 0 && targets.direct_points != 0)
	testing.expect(t, r.dummy_output != 0 && r.dummy_output != r.dummy_direct)
	testing.expect(t, targets.decals == 0 && targets.glass_points == 0)
	testing.expect(t, targets.contact_back == 0 && targets.post_hdr == {} && targets.post_ldr == 0)
	testing.expect_value(t, targets.direct_blockers == 0, r.hardware_rt)
	testing.expect(t, targets.contact != 0)
	for target in Transient_Target {
		texture := transient_slot(targets, target)^
		testing.expect_value(t, texture, entry.textures[target])
		testing.expect_value(t, texture != 0, entry.key.lives[target].first >= 0)
		if texture == 0 {continue}
		testing.expectf(t, rhi.texture_bytes(device, texture) == 0, "%v holds no memory of its own", target)
		desc := rhi.texture_desc(device, texture)
		bytes, align := rhi.texture_placement(device, desc)
		testing.expect(t, align > 0 && desc.offset % align == 0)
		alone += bytes
		for other, earlier in entry.textures {
			if other == 0 || earlier >= target || !overlap(entry.key.lives[target], entry.key.lives[earlier]) {continue}
			prior := rhi.texture_desc(device, other)
			size, _ := rhi.texture_placement(device, prior)
			testing.expectf(t, prior.offset + size <= desc.offset || desc.offset + bytes <= prior.offset, "%v and %v overlap", earlier, target)
		}
	}
	heap := rhi.heap_size(device, entry.heap)
	testing.expectf(t, heap > 0 && heap < alone, "the heap holds %d bytes for %d alone", heap, alone)
	held := entry.heap
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	testing.expect_value(t, entry.heap, held)
	// The depth of the mask of what is highlighted never leaves its pass: on a
	// GPU of tiles it holds no memory.
	if !testing.expect(t, ensure_highlight_targets(r, targets), r.error) {return}
	report, listed := rhi.device_memory_report(device, make([]rhi.Memory_Group, 256, context.temp_allocator))
	testing.expect(t, listed)
	when ODIN_OS == .Darwin {
		for group in report.groups {
			if group.name == "highlight depth" {testing.expect_value(t, group.bytes, u64(0))}
		}
	}
	coat := DEFAULT_MATERIAL
	coat.coat.weight = 0.5
	if !testing.expect(t, materials_set(r, {coat}), r.error) {return}
	if !testing.expect(t, scene_update(r, 0, {
		{object_id = 1, mesh = floor, transform = Mat4(1), tint = {1, 1, 1}, material = 1},
	}), r.error) {return}
	if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
	back := targets.contact_back
	if !testing.expect(t, back != 0) {return}
	held = r.transients[targets.transient - 1].heap
	away := camera
	away.position.x += 1000
	for view in ([2]Camera{away, camera}) {
		if !testing.expect(t, renderer_frame(r, {camera = view}), r.error) {return}
		testing.expect_value(t, targets.contact_back, back)
		testing.expect_value(t, r.transients[targets.transient - 1].heap, held)
	}
	testing.expect(t, renderer_main_pipeline(r, renderer_standard_pipeline(r, .Light)))
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	testing.expect(t, targets.contact == 0 && targets.contact_back == 0 && targets.direct_points != 0)
	if !testing.expect(t, scene_lights_given(r, nil, sun, {}), r.error) {return}
	if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
	testing.expect(t, targets.direct_points == 0 && targets.direct_samples == 0 &&
	                  targets.direct_sun == 0 && targets.direct_blockers == 0)
	fmt.printfln("transient targets at 1440x900: a heap of %.1f MiB in place of %.1f MiB", f64(heap) / (1 << 20), f64(alone) / (1 << 20))
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}
