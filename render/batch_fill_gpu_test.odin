package mirai_render

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"
import mm "mirai:std/math"

// A batch the GPU fills, with the stage of testdata/batch_fill.comp: what the
// Instances stage of a view writes is what the view draws, at most the room
// of the batch, and nothing when nothing writes it.

@(private = "file")
Fill_Test :: struct {
	handle:  Batch_Handle,
	written: u32, // instances the stage writes; 0: no pass
	target:  Batch_Target,
	bound:   bool, // pass_batch_target bound it in the Instances stage
	refused: bool, // and refused it in the Gbuffer stage
}

@(private = "file")
Fill_Params :: struct {
	target: [4]u32,
	anchor: [4]f32,
}

@(private = "file")
fill_record :: proc(s: ^Stage_Pass, user: rawptr) {
	f := cast(^Fill_Test)user
	if s.stage == .Gbuffer {
		_, wrong := pass_batch_target(s, 0, f.handle)
		f.refused = !wrong
		return
	}
	pipeline := stage_pipeline(s.pass.r, {stage = .Instances, shader = "batch_fill", name = "test batch fill"})
	target, ok := pass_batch_target(s, 0, f.handle)
	f.bound, f.target = ok, target
	if !ok || pipeline == 0 {return}
	params := Fill_Params{{target.first, target.count, target.capacity, f.written}, {target.anchor.x, target.anchor.y, target.anchor.z, 0}}
	pass_pipeline(s, pipeline)
	pass_batch_target(s, 0, f.handle)
	if pass_params(s, &params, size_of(params)) {pass_dispatch(s, (f.written + 63) / 64)}
}

@(private = "file")
fill_box :: proc(r: ^Renderer) -> Mesh_Handle {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	for n, face in ([6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
		u := Vec3{n.y, n.z, n.x}
		v := Vec3{n.y * u.z - n.z * u.y, n.z * u.x - n.x * u.z, n.x * u.y - n.y * u.x}
		for c, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {vertices[face * 4 + i] = {position = c * 0.5, normal = n, color = {1, 1, 1}}}
		base := u32(face * 4)
		quad := [6]u32{base, base + 1, base + 2, base, base + 2, base + 3}
		copy(indices[face * 6:], quad[:])
	}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

// Boxes along x over a floor: the view draws as many as the stage writes up
// to the room of the batch (visible instances besides the floor), none
// without a pass, and reserving the same room again takes no memory.
@(test)
a_batch_the_gpu_fills_draws_what_the_instances_stage_of_the_view_writes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 64, DEFAULT_SETTINGS, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	box := fill_box(r)
	floor := Instance_Desc{object_id = 1, mesh = box, transform = Mat4{40, 0, 0, 8, 0, 0.2, 0, -0.1, 0, 0, 40, 0, 0, 0, 0, 1}, tint = {0.2, 0.2, 0.2}}
	scene_given(r, {floor}, nil, {direction = {0.1, 1, 0.05}, color = {1, 1, 1}, illuminance = 3, enabled = true}, {sky = {0.3, 0.4, 0.6}})
	camera := Camera{position = {8, 30, 0.01}, forward = {0, -1, -0.0003}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	desc := Batch_Desc{mesh = box, tint = {0.9, 0.2, 0.1}}
	fill := Fill_Test{}
	handle, error := batch_reserve(r, 0, r.world_key, desc, 8, {-1, 0, -1}, {17, 1, 1})
	if !testing.expect_value(t, error, "") {return}
	fill.handle = handle
	held := len(r.scene.indices)
	again, kept := batch_reserve(r, handle, r.world_key, desc, 8, {-2, 0, -2}, {18, 1, 2})
	testing.expect(t, kept == "" && again == handle && len(r.scene.indices) == held, "the same room takes no memory")
	Case :: struct {written: u32, pass: bool, drawn: u32}
	cases := [?]Case{{0, false, 0}, {4, true, 4}, {64, true, 8}, {0, true, 0}}
	for c in cases {
		fill.written = c.written
		for _ in 0 ..< 4 {
			if c.pass {
				testing.expect(t, frame_node(r, {stage = .Instances, name = "fill_record", record = fill_record, user = &fill}))
				testing.expect(t, frame_node(r, {stage = .Gbuffer, name = "fill_record", record = fill_record, user = &fill}))
			}
			testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		}
		rhi.device_wait_idle(f.device)
		testing.expectf(t, r.stats.visible_instances == 1 + c.drawn, "%v: %d instances seen besides the floor", c, r.stats.visible_instances - 1)
		if c.pass {
			testing.expect(t, fill.bound && fill.refused, "the target is bound in the Instances stage alone")
			testing.expect(t, fill.target.capacity == 8 && fill.target.count + 1 == fill.target.first)
		}
	}
	_, refused := batch_reserve(r, handle, r.world_key, {mesh = box, flags = {.Casts_Shadow}}, 8, 0, 1)
	testing.expect(t, refused != "", "no ray meets what the GPU fills")
	testing.expect(t, batch_remove(r, handle))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A batch whose material uses a Surface program with `//! vertex` (Pieces)
// runs through raster_programs.comp, raster_vertices__Pieces (view and sun
// shadow) and vis_resolve__Pieces alongside a static batch in the same round:
// pixels appear where vertex() places them, the rest footprint shows the dark
// floor, and the static batch renders cleanly next to it.
@(test)
a_batch_with_a_vertex_program_draws_its_vertices_where_the_program_puts_them :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 128, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pieces := program_find(r, "Pieces", .Surface)
	if !testing.expect(t, pieces != nil && pieces.vertex.declared, "testdata has Pieces") {return}
	vertices := make([]asset.Vertex, 9, context.temp_allocator)
	for &v, i in vertices {
		x, z := f32(i % 3), f32(i / 3)
		v = {position = {x, 0, z}, normal = mm.normal_pack({0, 1, 0}), color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1), uv = {x / 2, z / 2}, uv1 = {f32(i), 0}}
	}
	indices := []u32{0, 3, 1, 1, 3, 4, 1, 4, 2, 2, 4, 5, 3, 6, 4, 4, 6, 7, 4, 7, 5, 5, 7, 8}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_chains_make({vertices = vertices}, indices, false, &g, context.temp_allocator)) {return}
	grid, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	box := fill_box(r)
	moving := DEFAULT_MATERIAL
	moving.program_id = pieces.id
	moving.custom_params = program_defaults(pieces)
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "progress"), {0, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "direction"), {1, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "distance"), {3, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "turn"), {0, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "reach"), {4, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "color"), {1, 0.05, 0.05, 0}))
	still := DEFAULT_MATERIAL
	still.base_color = {0.05, 0.15, 1}
	materials_set(r, {moving, still})
	floor := Instance_Desc{object_id = 1, mesh = box, transform = Mat4{30, 0, 0, 0, 0, 0.2, 0, -0.1, 0, 0, 30, 0, 0, 0, 0, 1}, tint = {0.08, 0.08, 0.08}}
	sun := Sun_Desc{direction = {0.15, 1, 0.1}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 0, scattering = 0}
	scene_given(r, {floor}, nil, sun, {})
	moved_inst := [1]Batch_Instance{batch_instance({-1, 1, -1}, mm.QUAT_IDENTITY, 1)}
	moved_h, err1 := batch_set(r, 0, r.world_key, {mesh = grid, material = 1, tint = {1, 1, 1}, flags = {.Casts_Shadow}}, moved_inst[:])
	if !testing.expect_value(t, err1, "") {return}
	static_inst := [1]Batch_Instance{batch_instance({-4, 1, 0}, mm.QUAT_IDENTITY, 2)}
	static_h, err2 := batch_set(r, 0, r.world_key, {mesh = box, material = 2, tint = {1, 1, 1}, flags = {.Casts_Shadow}}, static_inst[:])
	if !testing.expect_value(t, err2, "") {return}
	camera := Camera{position = {0, 14, 0.01}, forward = {0, -1, -0.0007}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect(t, r.scene.batch.ready_count == 1, "Pieces raster pipeline is ready and binned")
	pixels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	sample :: proc(pixels: []f16, w, h: u32, vp: Mat4, p: Vec3) -> Vec3 {
		clip := vp * Vec4{p.x, p.y, p.z, 1}
		ndc := clip.xy / clip.w
		x := clamp(int((ndc.x * 0.5 + 0.5) * f32(w)), 0, int(w) - 1)
		y := clamp(int((0.5 - ndc.y * 0.5) * f32(h)), 0, int(h) - 1)
		i := (y * int(w) + x) * 4
		return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
	}
	vp := proj * view
	rest_px := sample(pixels, r.targets.width, r.targets.height, vp, {0, 1, 0})
	moved_px := sample(pixels, r.targets.width, r.targets.height, vp, {3, 1, 0})
	static_px := sample(pixels, r.targets.width, r.targets.height, vp, {-4, 1, 0})
	testing.expectf(t, moved_px.r > 0.2 && moved_px.r > moved_px.g * 3, "displaced Pieces batch draws red at x=3, got %v", moved_px)
	testing.expectf(t, rest_px.r < rest_px.g * 1.5, "rest footprint x=0 is not red, got %v", rest_px)
	testing.expectf(t, static_px.b > 0.2 && static_px.b > static_px.r * 2, "static batch draws blue at x=-4, got %v", static_px)
	testing.expect(t, batch_remove(r, moved_h))
	testing.expect(t, batch_remove(r, static_h))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
