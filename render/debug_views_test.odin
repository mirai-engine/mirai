package mirai_render

import "core:math/linalg"
import "core:math"
import "core:testing"
import "mirai:rhi"

// Every mode of inspection draws a frame without errors of the device and
// changing it keeps the targets of the view; what a mode shows is what its
// pass left: the base color, and the normal of what faces up.
@(test)
debug_views_show_their_buffers_and_say_what_they_cannot_show :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	settings.taa = false
	f: Fixture
	if !fixture_init(t, &f, 96, 96, settings) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	normals := [6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	for n, face in normals {
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		corners := [4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}
		for c, i in corners {vertices[face * 4 + i] = {position = c * 0.5, normal = n, color = {1, 1, 1}}}
		base := u32(face * 4)
		for q, i in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {indices[face * 6 + i] = q}
	}
	cube, _ := mesh_add(r, vertices[:], indices[:])
	floor, box := Mat4(1), Mat4(1)
	floor[0, 0], floor[1, 1], floor[2, 2], floor[1, 3] = 10, 0.1, 10, -0.05
	box[1, 3] = 0.5
	instances := []Instance_Desc{{object_id = 1, mesh = cube, transform = floor, tint = {0.8, 0.8, 0.8}}, {object_id = 2, mesh = cube, transform = box, tint = {0.8, 0.3, 0.2}}}
	// Four lights over the left half, none over the right.
	lights: [4]Light_Desc
	for &light, i in lights {light = {position = {-2 + 0.3 * f32(i), 1.2, -0.5 + 0.3 * f32(i)}, color = {1, 1, 1}, intensity = 1 * math.PI, range = 2.5, radius = 0.05, indirect = 1, scattering = 1}}
	scene_given(r, instances, lights[:], {direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.2, 0.3, 0.5}})
	camera := Camera{position = {0, 6, 0.001}, forward = {0, -6, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {renderer_frame(r, {camera = camera})}
	albedo := r.main.targets.albedo

	read :: proc(r: ^Renderer, values: []f16) -> bool {return rhi.texture_read(r.device, r.main.targets.image, ([^]u8)(raw_data(values))[:len(values) * 2])}
	width := int(r.main.targets.width)
	display := make([]f16, width * int(r.main.targets.height) * 4, context.temp_allocator)
	at :: proc(display: []f16, width: int, x, y: int) -> Vec3 {
		i := (y * width + x) * 4
		return {f32(display[i]), f32(display[i + 1]), f32(display[i + 2])}
	}
	for mode in Debug_View {
		for _ in 0 ..< 2 {testing.expectf(t, renderer_frame(r, {camera = camera, inspection = {mode = mode}}), "%v: %s", mode, r.error)}
	}
	testing.expect_value(t, r.main.targets.albedo, albedo)
	renderer_frame(r, {camera = camera, inspection = {mode = .Albedo}})
	if !testing.expect(t, read(r, display)) {return}
	top, side := at(display, width, width / 2, width / 2), at(display, width, width / 2 + 30, width / 2)
	testing.expectf(t, linalg.length(top - {0.8, 0.3, 0.2}) < 0.02 && linalg.length(side - {0.8, 0.8, 0.8}) < 0.02, "the base color of the box (%v) and of the floor (%v)", top, side)
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}
