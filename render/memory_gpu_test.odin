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
	if !fixture_init(t, &f, 64, 64, DEFAULT_SETTINGS, desc = {allocator = limited}) {return}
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
// the sum of them, and none holds memory of its own.
@(test)
gpu_transient_targets_share_one_heap_of_the_stage_that_needs_most :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	f: Fixture
	if !fixture_init(t, &f, 1440, 900, settings) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	corners := [4]Vec3{{-10, 0, -10}, {10, 0, -10}, {10, 0, 10}, {-10, 0, 10}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, color = {1, 1, 1}}}
	floor, _ := mesh_add(r, vertices[:], {0, 2, 1, 0, 3, 2})
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
	decal := DEFAULT_MATERIAL
	decal.alpha_mode, decal.decal = .Decal, {writes = {.Color}}
	materials_set(r, {decal})
	testing.expect(t, scene_given(r, {{object_id = 1, mesh = floor, transform = Mat4(1), tint = {1, 1, 1}}, {object_id = 2, mesh = floor, transform = Mat4(1), material = 1, tint = {1, 1, 1}}}, nil, sun, {sky = {0.2, 0.3, 0.5}}), r.error)
	camera := Camera{position = {0, 2, 4}, forward = {0, -2, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(device)
	targets := &r.targets
	if !testing.expect(t, targets.transient > 0, "the view has its transient targets") {return}
	entry := &r.transients[targets.transient - 1]
	staged: [Transient_Stage]u64
	alone: u64
	descs := TRANSIENT_TARGETS
	for target in Transient_Target {
		texture := transient_slot(targets, target)^
		testing.expectf(t, texture == entry.textures[target] && texture != 0, "%v is the texture of the heap", target)
		testing.expectf(t, rhi.texture_bytes(device, texture) == 0, "%v holds no memory of its own", target)
		bytes := rhi.texture_desc_bytes(rhi.texture_desc(device, texture))
		staged[descs[target].stage] += bytes
		alone += bytes
	}
	heap := rhi.heap_size(device, entry.heap)
	most := max(staged[.Decals], staged[.Post])
	testing.expectf(t, heap >= most && heap < alone, "the heap holds %d bytes for stages of %v, %d alone", heap, staged, alone)
	fmt.printfln("transient targets at 1440x900: a heap of %.1f MiB in place of %.1f MiB", f64(heap) / (1 << 20), f64(alone) / (1 << 20))
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}
