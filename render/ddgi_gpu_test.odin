package mirai_render

import "core:math"
import "core:slice"
import "core:testing"
import "mirai:render/abi"
import "mirai:rhi"

@(private = "file")
at :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
unit_cube :: proc(r: ^Renderer) -> (Mesh_Handle, bool) {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	for face in 0 ..< 6 {
		n, u, v: Vec3
		axis, side := face / 2, f32(1 - 2 * (face % 2))
		n[axis], u[(axis + 1) % 3], v[(axis + 2) % 3] = side, side, 1
		for corner, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {
			vertices[face * 4 + i] = {position = corner * 0.5, normal = n, color = {1, 1, 1}, tangent = {u.x, u.y, u.z, 1}}
		}
		for q, i in ([6]u32{0, 1, 2, 0, 2, 3}) {indices[face * 6 + i] = u32(face * 4) + q}
	}
	return mesh_add(r, vertices[:], indices[:])
}

@(private = "file")
span :: proc(low, high: Vec3) -> Mat4 {return at((low + high) * 0.5, high - low)}

// The volume a closed room is lit by: cells of 1 m, the presets' High.
@(private = "file")
room_settings :: proc() -> Settings {
	settings := DEFAULT_SETTINGS
	settings.taa, settings.contact_occlusion = false, false
	settings.probe_grid, settings.probe_cascades, settings.probe_spacing = 24, 6, 1
	settings.probe_budget, settings.probe_rays = 256, 128
	return settings
}

@(private = "file")
ROOM_IMAGE :: 64

@(private = "file")
room_image :: proc(t: ^testing.T, f: ^Fixture) -> [][4]f16 {
	pixels := make([][4]f16, ROOM_IMAGE * ROOM_IMAGE, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, f.renderer.main.targets.display, slice.to_bytes(pixels)), f.renderer.error)
	return pixels
}

// Draws until the light says it settled. How many frames it took.
@(private = "file")
room_settle :: proc(t: ^testing.T, f: ^Fixture, frame: Frame_Desc, most: int) -> int {
	for n in 0 ..< most {
		if !testing.expect(t, fixture_frame(f, frame), f.renderer.error) {return n}
		if n > 8 && !renderer_gi_settling(f.renderer) {return n}
	}
	testing.expectf(t, false, "the light did not settle in %d frames", most)
	return most
}

// The walls, the floor and the furniture of a room of 6 by 3 by 8 m, open above.
@(private = "file")
room_walls :: proc(list: ^[dynamic]Instance_Desc, cube: Mesh_Handle, o: Vec3) {
	for box in ([][2]Vec3{
		{{-3.1, 0, -4.1}, {-3, 3, 4.1}}, {{3, 0, -4.1}, {3.1, 3, 4.1}}, {{-3, 0, -4.1}, {3, 3, -4}}, {{-3, 0, 4}, {3, 3, 4.1}},
		{{-3.1, -0.1, -4.1}, {3.1, 0, 4.1}}, {{-2, 0, -3}, {-1, 1.2, -2}}, {{-3, 2.4, -1}, {3, 2.7, -0.7}},
	}) {append(list, Instance_Desc{object_id = u64(len(list) + 1), mesh = cube, transform = span(box[0] + o, box[1] + o), tint = {0.7, 0.5, 0.4}})}
}

@(private = "file")
room_camera :: proc(o: Vec3) -> Camera {
	return {position = Vec3{1.5, 1.5, 3} + o, forward = {-0.4, 0.1, -1}, up = {0, 1, 0}, fov_y = 90, near = 0.05, far = 500, exposure = UNIT_EXPOSURE}
}

// A closed room under a bright sky stays dark when its ceiling is panels of
// 1 m, each small enough to be left out were it to move, drawn by their rows
// or by the batch that stands in for them. The probes above it see the open sky.
@(test)
ddgi_a_closed_room_of_small_panels_keeps_the_sky_out :: proc(t: ^testing.T) {
	sky := Vec3{1.06, 0.45, 0.35}
	for batched in ([]bool{false, true}) {
		f: Fixture
		if !fixture_init(t, &f, ROOM_IMAGE, ROOM_IMAGE, room_settings()) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		cube, added := unit_cube(r)
		if !testing.expect(t, added) {return}
		o := Vec3{0.24, 0.55, 0.87}
		list := make([dynamic]Instance_Desc, context.temp_allocator)
		room_walls(&list, cube, o)
		first := len(list)
		for x in -4 ..< 4 {
			for z in -5 ..< 5 {
				low := Vec3{f32(x), 3, f32(z)} + o
				append(&list, Instance_Desc{object_id = u64(len(list) + 1), mesh = cube, transform = span(low, low + {1, 0.1, 1}), tint = {0.7, 0.5, 0.4}})
			}
		}
		if !testing.expect(t, scene_given(r, list[:], nil, {}, {sky = sky}), r.error) {return}
		if batched {
			panels := make([]Batch_Instance, len(list) - first, context.temp_allocator)
			desc: Batch_Desc
			for &panel, i in panels {
				fits: bool
				desc, panel, fits = scene_stand_in(r, u32(first + i))
				testing.expect(t, fits)
			}
			_, problem := batch_set(r, 0, r.world_key, desc, panels)
			testing.expect_value(t, problem, "")
			for i in first ..< len(list) {scene_stood_in(r, u32(i), true)}
		}
		inside := Frame_Desc{camera = room_camera(o), inspection = {mode = .Probes}}
		room_settle(t, &f, inside, 4000)
		sum, most: Vec3
		for p in room_image(t, &f) {
			for c in 0 ..< 3 {sum[c] += f32(p[c]) / (ROOM_IMAGE * ROOM_IMAGE); most[c] = max(most[c], f32(p[c]))}
		}
		for c in 0 ..< 3 {
			testing.expectf(t, sum[c] < 0.002 * sky[c], "batched %v: channel %d holds %v of the sky", batched, c, sum[c] / sky[c])
			testing.expectf(t, most[c] < 0.02 * sky[c], "batched %v: channel %d holds %v of the sky at most", batched, c, most[c] / sky[c])
		}
		above := inside
		above.camera.position.y += 6
		above.camera.forward = {-0.2, -1, -0.4}
		room_settle(t, &f, above, 4000)
		open: Vec3
		for p in room_image(t, &f) {for c in 0 ..< 3 {open[c] += f32(p[c]) / (ROOM_IMAGE * ROOM_IMAGE)}}
		for c in 0 ..< 3 {testing.expectf(t, open[c] > 0.4 * sky[c], "batched %v: outside, channel %d holds %v of the sky", batched, c, open[c] / sky[c])}
		testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
	}
}

// A small thing that glows and never moved lights nothing through the probes,
// which meet it, as one that moves, which they do not: its light is that of
// the light inside it. A large one does.
@(test)
ddgi_the_glow_of_a_small_thing_is_left_to_its_light :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, ROOM_IMAGE, ROOM_IMAGE, room_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	cube, added := unit_cube(r)
	if !testing.expect(t, added) {return}
	for size in ([]f32{1, 1.3}) {
		list := make([dynamic]Instance_Desc, context.temp_allocator)
		room_walls(&list, cube, {})
		append(&list, Instance_Desc{object_id = 100, mesh = cube, transform = span({-3.1, 3, -4.1}, {3.1, 3.1, 4.1}), tint = {0.7, 0.5, 0.4}})
		append(&list, Instance_Desc{object_id = 101, mesh = cube, transform = at({1.5, 1, -2}, {size, size, size}), tint = {0.7, 0.5, 0.4}, emission = {5, 5, 5}})
		if !testing.expect(t, scene_given(r, list[:], nil, {}, {}), r.error) {return}
		room_settle(t, &f, {camera = room_camera({}), inspection = {mode = .Probes}}, 4000)
		mean: f32
		for p in room_image(t, &f) {mean += f32(p.x) / (ROOM_IMAGE * ROOM_IMAGE)}
		testing.expectf(t, mean < 1e-3 if size == 1 else mean > 0.05, "a glowing cube of %v m gives the probes %v", size, mean)
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// The most the mean of a channel of two images is apart, as a share of it.
@(private = "file")
room_apart :: proc(a, b: [][4]f16) -> (apart: Vec3) {
	for p, i in a {
		q := b[i]
		light := f32(q.x) + f32(q.y) + f32(q.z)
		if light < 1e-4 {continue}
		for c in 0 ..< 3 {apart[c] += abs(f32(p[c]) - f32(q[c])) / (f32(q[c]) + 0.02 * light) / f32(len(a))}
	}
	return
}

// Once the light says it settled it is the light the volume comes to, in each
// channel: at first, and after its lamps turn to another hue of the same
// luminance, which the luminance of the probes does not tell.
@(test)
ddgi_what_settles_is_the_light_it_comes_to_in_every_channel :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, ROOM_IMAGE, ROOM_IMAGE, room_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	cube, added := unit_cube(r)
	if !testing.expect(t, added) {return}
	o := Vec3{0.36, 0.05, 0.07}
	list := make([dynamic]Instance_Desc, context.temp_allocator)
	room_walls(&list, cube, o)
	append(&list, Instance_Desc{object_id = 100, mesh = cube, transform = span(Vec3{-3.1, 3, -4.1} + o, Vec3{3.1, 3.1, 4.1} + o), tint = {0.7, 0.5, 0.4}})
	frame := Frame_Desc{camera = room_camera(o), inspection = {mode = .Indirect}}
	for color, i in ([]Vec3{{1, 0.2, 0.1}, {0.1, 0.4675, 0.1}}) {
		lamps := [2]Light_Desc{
			{position = Vec3{0, 2.2, -2} + o, color = color, intensity = 120, range = 5, indirect = 1, scattering = 1},
			{position = Vec3{2, 2.6, 2} + o, color = color, intensity = 60, range = 5, indirect = 1, scattering = 1},
		}
		if !testing.expect(t, scene_given(r, list[:], lamps[:], {}, {}), r.error) {return}
		frames := room_settle(t, &f, frame, 4000)
		settled := room_image(t, &f)
		for _ in 0 ..< 1500 {r.gi_warm = true; fixture_frame(&f, frame)}
		apart := room_apart(settled, room_image(t, &f))
		for c in 0 ..< 3 {testing.expectf(t, apart[c] < 0.08, "light %d, settled in %d frames: channel %d is %v from where it comes to", i, frames, c, apart[c])}
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}
