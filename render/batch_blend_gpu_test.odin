package mirai_render

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:rhi"
import mm "mirai:std/math"

// The instances of a batch whose material blends (Blend, Additive) are drawn
// with the other blended surfaces of the view, a lit blend in the glass
// layers and an additive one by the forward pass: a blend covers the floor
// with its color, an additive one adds its emission, and a batch whose
// instances go draws nothing.
@(test)
the_instances_of_a_blended_batch_are_drawn_with_the_blends :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	blend := DEFAULT_MATERIAL
	blend.base_color, blend.opacity, blend.alpha_mode, blend.roughness = {1, 0, 0}, 0.6, .Blend, 0.5
	additive := DEFAULT_MATERIAL
	additive.base_color, additive.opacity, additive.alpha_mode, additive.emission = {0, 0, 0}, 1, .Additive, {0, 4, 0}
	materials_set(r, {blend, additive})
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	sheet, _ := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	ground := Mat4(1)
	ground[0, 0], ground[2, 2] = 20, 20
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = ground, tint = {1, 1, 1}}
	sun := Sun_Desc{direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, {floor}, nil, sun, {})
	camera := Camera{position = {0, 6, 0}, forward = {0, -6, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	spots := [2]Vec3{{-1.5, 1, 0}, {1.5, 1, 0}}
	shown :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, spots: [2]Vec3) -> (seen: [2]Vec3) {
		r := f.renderer
		for _ in 0 ..< 3 {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
		view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
		for spot, k in spots {
			clip := (proj * view) * Vec4{spot.x, spot.y, spot.z, 1}
			ndc := clip.xy / clip.w
			x, y := int((ndc.x * 0.5 + 0.5) * f32(r.targets.width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.height))
			i := (y * int(r.targets.width) + x) * 4
			seen[k] = {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
		}
		return
	}
	open := shown(t, &f, camera, spots)
	instances := [2]Batch_Instance{batch_instance(spots[0], mm.QUAT_IDENTITY, 2), batch_instance(spots[1], mm.QUAT_IDENTITY, 2)}
	Case :: struct {material: Material_Handle, name: string}
	cases := [?]Case{{1, "blend"}, {2, "additive"}}
	handle: Batch_Handle
	for c in cases {
		error: string
		handle, error = batch_set(r, handle, r.world_key, {mesh = sheet, material = c.material, flags = {.Casts_Shadow, .Ray_Visible}}, instances[:])
		if !testing.expect_value(t, error, "") {return}
		seen := shown(t, &f, camera, spots)
		testing.expectf(t, r.scene.batch.blended == 2, "%s: both instances blend", c.name)
		for k in 0 ..< 2 {
			switch c.name {
			case "blend":
				testing.expectf(t, seen[k].g < 0.6 * open[k].g && seen[k].r > 0.3 * open[k].r, "%s instance %d covers the floor with its red: %v over %v", c.name, k, seen[k], open[k])
			case "additive":
				testing.expectf(t, seen[k].g > open[k].g + 0.5 && abs(seen[k].r - open[k].r) < 0.1 * open[k].r + 0.02, "%s instance %d adds its green: %v over %v", c.name, k, seen[k], open[k])
			}
		}
	}
	testing.expect(t, batch_remove(r, handle))
	gone := shown(t, &f, camera, spots)
	testing.expectf(t, abs(gone[0].g - open[0].g) < 0.02 && r.scene.batch.blended == 0, "a batch that goes draws nothing: %v over %v", gone[0], open[0])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The Surface program of the material of a batch reads the four numbers the
// game gives each of its instances (Mirai_Surface_Context.custom), in the
// G-buffer and in the forward pass of the blends; an instance of the scene
// with the same material reads zeros.
@(test)
the_surface_program_of_a_batch_reads_the_custom_numbers_of_each_instance :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	custom := program_find(r, "Custom", .Surface)
	if !testing.expect(t, custom != nil, "the tests have the Custom program") {return}
	opaque := DEFAULT_MATERIAL
	opaque.program_id = custom.id
	additive := opaque
	additive.alpha_mode = .Additive
	materials_set(r, {opaque, additive})
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	sheet, _ := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	ground := Mat4(1)
	ground[0, 0], ground[2, 2] = 20, 20
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = ground, tint = {1, 1, 1}}
	scene_given(r, {floor}, nil, {direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {})
	camera := Camera{position = {0, 6, 0}, forward = {0, -6, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	spots := [3]Vec3{{-2, 1, 0}, {0, 1, 0}, {2, 1, 0}}
	instances := [2]Batch_Instance{batch_instance(spots[0], mm.QUAT_IDENTITY, 1.5), batch_instance(spots[1], mm.QUAT_IDENTITY, 1.5)}
	numbers := [2][4]f32{{3, 0, 0, 0}, {0, 3, 0, 0}}
	handle: Batch_Handle
	for material in ([]Material_Handle{1, 2}) {
		error: string
		handle, error = batch_set(r, handle, r.world_key, {mesh = sheet, material = material}, instances[:], nil, numbers[:])
		if !testing.expect_value(t, error, "") {return}
		lone := Mat4(1)
		lone[0, 0], lone[2, 2], lone[0, 3], lone[1, 3] = 1.5, 1.5, spots[2].x, spots[2].y
		scene_given(r, {floor, {object_id = 2, mesh = sheet, transform = lone, material = material, tint = {1, 1, 1}}}, nil, {direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {})
		for _ in 0 ..< 3 {testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
		view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
		seen: [3]Vec3
		for spot, k in spots {
			clip := (proj * view) * Vec4{spot.x, spot.y, spot.z, 1}
			x, y := int((clip.x / clip.w * 0.5 + 0.5) * f32(r.targets.width)), int((0.5 - clip.y / clip.w * 0.5) * f32(r.targets.height))
			i := (y * int(r.targets.width) + x) * 4
			seen[k] = {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
		}
		testing.expectf(t, seen[0].r > 2 * seen[0].g + 0.3 && seen[1].g > 2 * seen[1].r + 0.3, "material %d: each instance glows with its own numbers: %v", material, seen)
		if material == 1 {testing.expectf(t, seen[2].r < 0.3 && seen[2].g < 0.3, "an instance of the scene reads zeros: %v", seen[2])}
	}
	_, refused := batch_set(r, handle, r.world_key, {mesh = sheet, material = 1}, instances[:], nil, numbers[:1])
	testing.expect(t, refused != "", "numbers that are not one an instance are refused")
	testing.expect(t, batch_remove(r, handle))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A view with both a glass scene instance and a blended instanced batch renders
// cleanly (translucent_before_glass reads the batch's bounds without indexing s.instances OOB).
@(test)
a_blended_batch_coexists_with_glass_in_the_same_view :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	glass := DEFAULT_MATERIAL
	glass.alpha_mode = .Blend
	glass.transmission = 0.8
	glass.roughness = 0.05
	blend := DEFAULT_MATERIAL
	blend.alpha_mode = .Blend
	blend.base_color, blend.opacity = {0.1, 0.85, 0.2}, 0.6
	blend.emission = {0, 0.4, 0}
	materials_set(r, {glass, blend})
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	sheet, _ := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	pane := Mat4(1)
	pane[0, 0], pane[2, 2], pane[1, 3] = 2, 2, 1
	floor := Mat4(1)
	floor[0, 0], floor[2, 2] = 20, 20
	scene_given(r, {{object_id = 1, mesh = sheet, transform = floor, tint = {1, 1, 1}}, {object_id = 2, mesh = sheet, transform = pane, material = 1, tint = {1, 1, 1}}}, nil, {direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {})
	instances := [2]Batch_Instance{batch_instance({0, 2, 0}, mm.QUAT_IDENTITY, 1), batch_instance({0, 0.5, 0}, mm.QUAT_IDENTITY, 1)}
	handle, err := batch_set(r, 0, r.world_key, {mesh = sheet, material = 2}, instances[:], nil, nil)
	if !testing.expect_value(t, err, "") {return}
	camera := Camera{position = {0, 6, 0}, forward = {0, -6, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 2 {testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)}
	testing.expect(t, batch_remove(r, handle))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
