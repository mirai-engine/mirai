package mirai_render

import "core:math"
import "core:math/linalg"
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
	came:    f32, // metres along x each came since the frame before, of a batch that moves
	scales:  [2]f32, // of each now, and in the frame before
	target:  Batch_Target,
	bound:   bool, // pass_batch_target bound it in the Instances stage
	refused: bool, // and refused it in the Lit stage
}

@(private = "file")
Fill_Params :: struct {
	target:   [4]u32,
	anchor:   [4]f32,
	previous: [4]u32,
	scales:   [4]f32,
}

@(private = "file")
fill_record :: proc(s: ^Stage_Pass, user: rawptr) {
	f := cast(^Fill_Test)user
	if s.stage == .Lit {
		_, wrong := pass_batch_target(s, 0, f.handle)
		f.refused = !wrong
		return
	}
	pipeline := stage_pipeline(s.pass.r, {stage = .Instances, shader = "batch_fill", name = "test batch fill"})
	target, ok := pass_batch_target(s, 0, f.handle)
	f.bound, f.target = ok, target
	if !ok || pipeline == 0 {return}
	params := Fill_Params{{target.first, target.count, target.capacity, f.written}, {target.anchor.x, target.anchor.y, target.anchor.z, f.came}, {0 = target.previous}, {f.scales[0], f.scales[1], 0, 0}}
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
	fill := Fill_Test{scales = 1}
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
				testing.expect(t, frame_node(r, {stage = .Lit, name = "fill_record", record = fill_record, user = &fill}))
			}
			testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		}
		rhi.device_wait_idle(f.device)
		testing.expectf(t, r.stats.visible_instances == 1 + c.drawn, "%v: %d instances seen besides the floor", c, r.stats.visible_instances - 1)
		if c.pass {
			testing.expect(t, fill.bound && fill.refused, "the target is bound in the Instances stage alone")
			testing.expect(t, fill.target.capacity == 8 && fill.target.count + 1 == fill.target.first && fill.target.previous == 0)
		}
	}
	_, refused := batch_reserve(r, handle, r.world_key, {mesh = box, flags = {.Ray_Visible}}, 8, 0, 1)
	testing.expect(t, refused != "", "no ray meets what the GPU fills")
	testing.expect(t, batch_remove(r, handle))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A row of boxes over a floor, seen from above with the sun low along z: the
// motion of a pixel of one is from where its stage says it was and how large
// in the frame before, even a point, zero for a batch that does not move, and
// the floor behind it is in its shadow only while the batch casts.
@(test)
a_batch_the_gpu_fills_has_the_motion_and_the_sun_shadow_it_is_given :: proc(t: ^testing.T) {
	W, H :: 128, 96
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, W, H, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	box := fill_box(r)
	floor := Instance_Desc{object_id = 1, mesh = box, transform = Mat4{40, 0, 0, 8, 0, 0.2, 0, -0.1, 0, 0, 40, 0, 0, 0, 0, 1}, tint = {0.5, 0.5, 0.5}}
	scene_given(r, {floor}, nil, {direction = {0, 1, 1}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {})
	camera := Camera{position = {8, 14, 0.01}, forward = {0, -1, -0.0007}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	view, proj, _ := camera_matrices(camera, f32(W) / f32(H))
	at :: proc(vp: Mat4, p: Vec3) -> [2]f32 {
		clip := vp * Vec4{p.x, p.y, p.z, 1}
		return {(clip.x / clip.w * 0.5 + 0.5) * W, (0.5 - clip.y / clip.w * 0.5) * H}
	}
	vp := proj * view
	// The fifth box, and the floor its shadow falls on, along -z. The middle
	// of a pixel near a corner of its top, which a scale moves.
	middle, shaded := Vec3{8, 0.5, 0}, Vec3{8, 0, -1}
	p := linalg.floor(at(vp, middle + {0.4, 0.5, 0.3})) + 0.5
	seen := linalg.inverse(vp) * Vec4{p.x / W * 2 - 1, 1 - p.y / H * 2, 0.5, 1}
	ray := seen.xyz / seen.w - camera.position
	top := camera.position + ray * ((middle.y + 0.5 - camera.position.y) / ray.y)
	STEP :: f32(0.5)
	Case :: struct {
		flags:  Batch_Flags,
		came:   f32,
		before: f32, // its scale in the frame before; 1 now
	}
	cases := [?]Case{
		{{}, STEP, 0.5},
		{{.Moving}, 0, 1},
		{{.Moving}, STEP, 1},
		{{.Moving}, 0, 0.5},
		{{.Moving}, 0, 0},
		{{.Moving, .Casts_Shadow}, STEP, 1.5},
		{{.Casts_Shadow}, STEP, 0.5},
	}
	fill: Fill_Test
	lit: f32
	for c in cases {
		error: string
		fill.handle, error = batch_reserve(r, fill.handle, r.world_key, {mesh = box, tint = {0.9, 0.2, 0.1}, flags = c.flags}, 16, {-1, 0, -1}, {33, 1, 1})
		if !testing.expect_value(t, error, "") {return}
		fill.written, fill.came, fill.scales = 9, c.came, {1, c.before}
		for _ in 0 ..< 3 {
			testing.expect(t, frame_node(r, {stage = .Instances, name = "fill_record", record = fill_record, user = &fill}))
			testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Motion}}), r.error)
		}
		rhi.device_wait_idle(f.device)
		testing.expectf(t, fill.bound && (fill.target.previous != 0) == (.Moving in c.flags), "%v: %v", c, fill.target)
		motion := make([][2]f16, W * H, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.motion, mem.slice_data_cast([]u8, motion)), rhi.device_error(f.device))
		moved := motion[int(p.y) * W + int(p.x)]
		given := [2]f32{f32(moved.x) * W, f32(moved.y) * H}
		expected := at(vp, middle - {c.came, 0, 0} + (top - middle) * c.before) - p if .Moving in c.flags else 0
		testing.expectf(t, abs(given.x - expected.x) < 0.1 && abs(given.y - expected.y) < 0.1, "%v: a motion of %v pixels, not %v", c, given, expected)
		for first, i in ([2]u32{fill.target.first, fill.target.previous}) {
			if first == 0 {continue}
			held: [1]Batch_Instance
			testing.expect(t, rhi.buffer_read_slice(f.device, r.scene.index_buffer, u64(first) * 4, held[:]), rhi.device_error(f.device))
			_, scale := batch_instance_unpack(held[0])
			testing.expectf(t, scale == fill.scales[i], "%v: a scale of %v in the pool, not %v", c, scale, fill.scales[i])
		}
		for _ in 0 ..< 3 {
			testing.expect(t, frame_node(r, {stage = .Instances, name = "fill_record", record = fill_record, user = &fill}))
			testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		}
		rhi.device_wait_idle(f.device)
		pixels := make([][4]f16, W * H, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
		q := at(vp, shaded)
		light := f32(pixels[int(q.y) * W + int(q.x)].g)
		if c.flags == {} {lit = light}
		if .Casts_Shadow in c.flags {
			testing.expectf(t, light < 0.3 * lit, "%v: the floor behind the box is in its shadow: %v, %v lit", c, light, lit)
		} else {
			testing.expectf(t, light > 0.1 && abs(light - lit) < 0.05 * lit, "%v: the floor behind the box is lit: %v, %v without flags", c, light, lit)
		}
	}
	testing.expect(t, len(r.scene.batch.hw) == 0 && len(r.scene.batch.traced) == 0, "no ray meets it")
	testing.expect(t, batch_remove(r, fill.handle))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A batch whose material uses a Surface program with `//! vertex` (Pieces)
// runs through raster_programs.comp, raster_vertices__Pieces (view and sun
// shadow) and vis_shade__Pieces alongside a static batch in the same round:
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
	if !testing.expect(t, asset.mesh_build({vertices = vertices}, indices, &g, context.temp_allocator)) {return}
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
