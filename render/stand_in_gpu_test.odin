package mirai_render

import "core:math/linalg"
import "core:testing"
import "mirai:rhi"
import mm "mirai:std/math"

// A batch that stands in for instances draws the image they drew, with the
// same shadows and rays, and taking one out leaves it.
@(test)
gpu_a_batch_that_stands_in_draws_the_same_image :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	cube := cube_mesh_add(r)
	COUNT :: 16
	instances: [COUNT + 1]Instance_Desc
	instances[COUNT] = {object_id = 99, mesh = cube, transform = linalg.matrix4_translate(Vec3{0, -0.6, 0}) * linalg.matrix4_scale(Vec3{30, 0.2, 30}), tint = 0.7}
	for &desc, i in instances[:COUNT] {
		turn := mm.quat_axis_angle(linalg.normalize(Vec3{0.3, 1, 0.2}), 0.7 * f32(i))
		place := mm.Transform{position = {f32(i % 4) * 2 - 3, 0.3, f32(i / 4) * 2 - 3}, rotation = turn, scale = {0.7, 1.3, 0.9}}
		desc = {object_id = u64(i + 1), mesh = cube, transform = mm.transform_matrix(place), tint = {0.9, 0.5, 0.3}}
	}
	sun := Sun_Desc{direction = linalg.normalize(Vec3{0.4, 1, 0.3}), color = 1, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
	lamp := Light_Desc{position = {0, 4, 0}, color = {0.4, 0.6, 1}, intensity = 20, range = 20, radius = 0.05, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances[:], {lamp}, sun, {sky = 0.2}), r.error)
	camera := Camera{position = {5, 5, 7}, forward = {-5, -5, -7}, up = {0, 1, 0}, fov_y = 55, near = 0.1, far = 100, exposure = UNIT_EXPOSURE}
	shot :: proc(t: ^testing.T, r: ^Renderer, camera: Camera) -> []u8 {
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, _, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		return pixels
	}
	// Levels of 255 the mean of the channels is apart, and how many channels are over 12.
	apart :: proc(a, b: []u8) -> (mean: f32, far: int) {
		sum: int
		for v, i in a {
			d := abs(int(v) - int(b[i]))
			sum += d
			far += int(d > 12)
		}
		return f32(sum) / f32(len(a)), far
	}
	alone := shot(t, r, camera)
	defer delete(alone)
	drawn := r.stats.visible_instances
	batch: [COUNT]Batch_Instance
	desc: Batch_Desc
	for &instance, i in batch {
		ok: bool
		desc, instance, ok = scene_stand_in(r, u32(i))
		testing.expectf(t, ok, "instance %d can be of a batch", i)
	}
	r.scene.changes, r.scene.occluders = {}, {}
	handle, problem := batch_set(r, 0, r.world_key, desc, batch[:])
	testing.expect_value(t, problem, "")
	for i in 0 ..< COUNT {scene_stood_in(r, u32(i), true)}
	testing.expect(t, r.scene.changes.count == 0 && !r.scene.changes.all && r.scene.occluders.count == 0, "the light and the shadows are told of nothing")
	together := shot(t, r, camera)
	defer delete(together)
	mean, far := apart(alone, together)
	testing.expectf(t, mean < 0.05 && far < 40, "the batch: %v apart, %d channels far", mean, far)
	testing.expect_value(t, r.stats.visible_instances, drawn)
	// Two leave it: their rows draw them again, and the points they leave nothing.
	for k in ([]u32{0, 7}) {
		batch_stand_in_drop(r, handle, k)
		scene_stood_in(r, k, false)
	}
	apart_again := shot(t, r, camera)
	defer delete(apart_again)
	mean, far = apart(alone, apart_again)
	testing.expectf(t, mean < 0.05 && far < 40, "with two out: %v apart, %d channels far", mean, far)
	testing.expect_value(t, r.stats.visible_instances, drawn)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(private = "file")
cube_mesh_add :: proc(r: ^Renderer) -> Mesh_Handle {
	vertices := make([dynamic]Mesh_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for axis in 0 ..< 3 {
		for side in ([2]f32{-1, 1}) {
			n, u: Vec3
			n[axis], u[(axis + 1) % 3] = side, 1
			v := linalg.cross(n, u)
			first := u32(len(vertices))
			for c in ([4][2]f32{{-0.5, -0.5}, {0.5, -0.5}, {0.5, 0.5}, {-0.5, 0.5}}) {
				append(&vertices, Mesh_Vertex{position = n * 0.5 + u * c.x + v * c.y, normal = n, tangent = {u.x, u.y, u.z, 1}, uv = c + 0.5, color = 1})
			}
			append(&indices, first, first + 1, first + 2, first, first + 2, first + 3)
		}
	}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}
