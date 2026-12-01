package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:rhi"

@(private = "file")
taa_expect_clean :: proc(t: ^testing.T, d: ^rhi.Device) {
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(d), rhi.device_validation_message(d))
}

@(private = "file")
taa_cube_mesh :: proc(material: Material_Handle = 0) -> ([24]Mesh_Vertex, [36]u32) {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	normals := [6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	uv_corners := [4]Vec2{{0, 1}, {1, 1}, {1, 0}, {0, 0}}
	for n, face in normals {
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		corners := [4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}
		for c, i in corners {vertices[face * 4 + i] = {position = c * 0.5, normal = n, uv = uv_corners[i], color = {1, 1, 1}, material = material}}
		base := u32(face * 4)
		quad := [6]u32{base, base + 1, base + 2, base, base + 2, base + 3}
		for q, i in quad {indices[face * 6 + i] = q}
	}
	return vertices, indices
}

@(private = "file")
taa_trs :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
taa_project :: proc(r: ^Renderer, camera: Camera, world: Vec3) -> [2]int {
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{world.x, world.y, world.z, 1}
	ndc := clip.xy / clip.w
	return {int((ndc.x * 0.5 + 0.5) * f32(r.targets.output_width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.output_height))}
}

@(private = "file")
taa_read_frames :: proc(t: ^testing.T, f: ^Fixture, out: []f16) -> bool {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	return golden_read_texture(f.device, r.main.targets.taa_frames[(r.main.frames - 1) % 2], mem.slice_data_cast([]u8, out))
}

@(private = "file")
taa_read_color :: proc(t: ^testing.T, f: ^Fixture, out: []f16) -> bool {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	return golden_read_texture(f.device, r.main.targets.taa[(r.main.frames - 1) % 2], mem.slice_data_cast([]u8, out))
}

// Smooth motion-dependent history confidence: crossing 0.25 output pixels per
// frame does not drop accumulation to the fast-motion floor, while fast camera
// translation tapers the frame cap down below 10 to keep motion crisp.
@(test)
taa_smooth_motion_confidence_across_subpixel_speeds :: proc(t: ^testing.T) {
	W :: 128
	H :: 96
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.taa = true
	if !fixture_init(t, &f, W, H, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer

	vertices, indices := taa_cube_mesh()
	mesh, added := mesh_add(r, vertices[:], indices[:])
	testing.expect(t, added, r.error)

	// Large lit backdrop wall at z = 0, viewed from z = 5.
	// At fov_y = 50 deg, height at z = 0 is 2 * 5 * tan(25 deg) ~= 4.663 m,
	// width at aspect 128/96 is ~6.217 m -> 1 output pixel ~= 0.0486 m.
	wall := Instance_Desc{object_id = 1, mesh = mesh, transform = taa_trs({0, 0, -0.5}, {20, 12, 1}), tint = {0.45, 0.45, 0.45}}
	sun := Sun_Desc{direction = {0, 0.3, 1}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, {wall}, nil, sun, {sky = {0.2, 0.2, 0.25}}))

	frames_buf := make([]f16, W * H)
	defer delete(frames_buf)
	center_idx := (H / 2) * W + (W / 2)

	// 1) Still camera: accumulates up to the full 64-frame still cap.
	cam := Camera{position = {0, 0, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 68 {
		if !testing.expect(t, renderer_frame(f.renderer, {camera = cam}), r.error) {return}
	}
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	still_frames := f32(frames_buf[center_idx])

	// 2) Slow pan at ~0.45 output px/frame (just above the old 0.25 px cutoff):
	// smooth curve keeps high confidence rather than snapping down to 10.
	slow_step := f32(0.45 * 0.0486)
	for _ in 0 ..< 16 {
		cam.position.x += slow_step
		if !testing.expect(t, renderer_frame(f.renderer, {camera = cam}), r.error) {return}
	}
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	slow_frames := f32(frames_buf[center_idx])

	// 3) Fast translation at ~4.0 output px/frame: frame cap tapers below 10
	// so moving textures stay responsive with less reprojection blur.
	fast_step := f32(4.0 * 0.0486)
	for _ in 0 ..< 12 {
		cam.position.x += fast_step
		if !testing.expect(t, renderer_frame(f.renderer, {camera = cam}), r.error) {return}
	}
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	fast_frames := f32(frames_buf[center_idx])

	testing.expectf(t, still_frames > 55, "still pixel accumulates toward 64-frame cap: %f", still_frames)
	testing.expectf(t, slow_frames > 25 && slow_frames < still_frames, "0.45 px/frame smoothly eases below still without dropping to 10: %f (still=%f)", slow_frames, still_frames)
	testing.expectf(t, fast_frames < 8.5 && fast_frames > 2.0, "4 px/frame tapers history cap below 8.5 for crisp translation: %f", fast_frames)

	// 4) High-contrast thin vertical strips (foliage/edge proxy) panning across
	// ~0.5 px/frame stay temporally damped rather than flickering violently.
	strips: [5]Instance_Desc
	strips[0] = Instance_Desc{object_id = 1, mesh = mesh, transform = taa_trs({0, 0, -1.0}, {24, 12, 0.5}), tint = {0.03, 0.03, 0.03}}
	for i in 0 ..< 4 {
		x := f32(-0.6 + f32(i) * 0.4)
		strips[i + 1] = Instance_Desc{object_id = u64(i + 2), mesh = mesh, transform = taa_trs({x, 0, 0.0}, {0.045, 3.0, 0.045}), tint = {0.85, 0.9, 0.4}}
	}
	testing.expect(t, scene_given(r, strips[:], nil, sun, {sky = {0.05, 0.05, 0.05}}))
	edge_cam := Camera{position = {0, 0, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 12 {
		if !testing.expect(t, renderer_frame(f.renderer, {camera = edge_cam}), r.error) {return}
	}
	edge_step := f32(0.5 * 0.0486)
	prev_sum := f32(0)
	max_jump := f32(0)
	color_buf := make([]f16, W * H * 4)
	defer delete(color_buf)
	for step_i in 0 ..< 10 {
		edge_cam.position.x += edge_step
		if !testing.expect(t, renderer_frame(f.renderer, {camera = edge_cam}), r.error) {return}
		testing.expect(t, taa_read_color(t, &f, color_buf))
		row_sum := f32(0)
		for x in 24 ..< W - 24 {
			row_sum += f32(color_buf[((H / 2) * W + x) * 4 + 1])
		}
		if step_i > 0 {max_jump = max(max_jump, abs(row_sum - prev_sum) / max(prev_sum, 1e-4))}
		prev_sum = row_sum
	}
	testing.expectf(t, max_jump < 0.15, "thin moving strips stay temporally stable across 0.5 px/frame pan: max relative jump=%f", max_jump)
	taa_expect_clean(t, f.device)
}

// Under camera translation, anti-ringing prevents negative or overshooting
// halos next to bright HDR edges while mid-contrast surface texture retains
// clear contrast instead of blurring flat.
@(test)
taa_translation_sharpness_and_anti_ringing :: proc(t: ^testing.T) {
	W :: 128
	H :: 96
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.taa = true
	if !fixture_init(t, &f, W, H, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer

	// Mid-contrast vertical stripe texture (alternating ~0.25 and ~0.55 linear).
	TEX :: 64
	texels := make([]u8, TEX * TEX * 4)
	defer delete(texels)
	for y in 0 ..< TEX {
		for x in 0 ..< TEX {
			bright := ((x / 2) % 2) == 0
			v := u8(195) if bright else u8(135)
			i := (y * TEX + x) * 4
			texels[i], texels[i + 1], texels[i + 2], texels[i + 3] = v, v, v, 255
		}
	}
	stripe_tex, tex_ok := texture_add(r, {pixels = texels, width = TEX, height = TEX, srgb = true, name = "taa stripes"})
	testing.expect(t, tex_ok, r.error)

	striped_mat := DEFAULT_MATERIAL
	striped_mat.base_color = {1, 1, 1}
	striped_mat.roughness = 0.9
	striped_mat.textures[.Base_Color] = stripe_tex
	materials_set(r, {striped_mat})

	v_striped, idx_striped := taa_cube_mesh(1)
	striped_mesh, ok1 := mesh_add(r, v_striped[:], idx_striped[:])
	v_plain, idx_plain := taa_cube_mesh(0)
	plain_mesh, ok2 := mesh_add(r, v_plain[:], idx_plain[:])
	testing.expect(t, ok1 && ok2, r.error)

	instances := []Instance_Desc{
		// Striped wall on the left/center for translation sharpness check.
		{object_id = 1, mesh = striped_mesh, transform = taa_trs({-1.0, 0, -0.5}, {6.0, 6.0, 1.0}), tint = {1, 1, 1}},
		// Dark wall behind bright emissive step on the right for anti-ringing check.
		{object_id = 2, mesh = plain_mesh, transform = taa_trs({3.5, 0, -0.5}, {6.0, 6.0, 1.0}), tint = {0.02, 0.02, 0.02}},
		{object_id = 3, mesh = plain_mesh, transform = taa_trs({3.5, 0, 0.1}, {0.8, 3.0, 0.2}), tint = {0, 0, 0}, emission = {20, 20, 20}},
	}
	sun := Sun_Desc{direction = {0, 0.2, 1}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0.1, 0.1, 0.1}}))

	// Translate horizontally at ~3.0 output px/frame across 14 frames.
	cam := Camera{position = {0.0, 0, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	step := f32(3.0 * 0.0486)
	for _ in 0 ..< 14 {
		cam.position.x += step
		if !testing.expect(t, renderer_frame(f.renderer, {camera = cam}), r.error) {return}
	}

	color := make([]f16, W * H * 4)
	defer delete(color)
	testing.expect(t, taa_read_color(t, &f, color))

	// All resolved pixels must be finite and non-negative (no ringing negatives).
	min_val := f32(1e30)
	max_val := f32(-1e30)
	non_finite := 0
	for i in 0 ..< W * H {
		for c in 0 ..< 3 {
			v := f32(color[i * 4 + c])
			if math.is_nan(v) || math.is_inf(v) {
				non_finite += 1
				continue
			}
			min_val = min(min_val, v)
			max_val = max(max_val, v)
		}
	}
	testing.expect_value(t, non_finite, 0)
	testing.expectf(t, min_val >= 0, "anti-ringing keeps all channels non-negative: min=%f", min_val)

	// Check stripe contrast on the left translating region (row H/2, x in 16..56).
	row_min := f32(1e30)
	row_max := f32(0)
	row := H / 2
	for x in 16 ..< 56 {
		g := f32(color[(row * W + x) * 4 + 1])
		row_min = min(row_min, g)
		row_max = max(row_max, g)
	}
	contrast := (row_max - row_min) / max(row_max, 1e-4)
	testing.expectf(t, contrast > 0.20, "translating stripes retain crisp contrast: min=%f max=%f ratio=%f", row_min, row_max, contrast)
	taa_expect_clean(t, f.device)
}

// Preserves Mirai's thin-wire disocclusion protection, wide-occluder
// disocclusion reset, reactive mask responsiveness, and direct_marks shadow
// change resets with TAA enabled.
@(test)
taa_preserves_thin_wire_disocclusion_reactive_and_shadow_marks :: proc(t: ^testing.T) {
	W :: 128
	H :: 96
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.taa = true
	if !fixture_init(t, &f, W, H, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer

	additive_mat := DEFAULT_MATERIAL
	additive_mat.base_color = {0, 0, 0}
	additive_mat.emission = {1.5, 1.5, 0}
	additive_mat.alpha_mode = .Additive
	additive_mat.opacity = 1
	additive_mat.transmission = 1
	materials_set(r, {additive_mat})

	v_plain, idx_plain := taa_cube_mesh(0)
	plain_mesh, ok1 := mesh_add(r, v_plain[:], idx_plain[:])
	v_add, idx_add := taa_cube_mesh(1)
	add_mesh, ok2 := mesh_add(r, v_add[:], idx_add[:])
	testing.expect(t, ok1 && ok2, r.error)

	// Part A: Wide occluder disocclusion + thin wire + reactive additive patch.
	backdrop := Instance_Desc{object_id = 1, mesh = plain_mesh, transform = taa_trs({0, 0, -2.0}, {14, 10, 0.5}), tint = {0.1, 0.2, 0.85}}
	wide_block := Instance_Desc{object_id = 2, mesh = plain_mesh, transform = taa_trs({-1.2, 0, 1.5}, {1.6, 1.6, 0.2}), tint = {0.1, 0.85, 0.1}}
	thin_wire := Instance_Desc{object_id = 3, mesh = plain_mesh, transform = taa_trs({0.0, 0, 1.5}, {0.035, 3.0, 0.035}), tint = {0.95, 0.1, 0.1}, emission = {4, 0, 0}}
	reactive_patch := Instance_Desc{object_id = 4, mesh = add_mesh, transform = taa_trs({1.4, 0, 1.0}, {1.2, 1.2, 0.1}), tint = {1, 1, 1}}

	sun := Sun_Desc{direction = {0.1, 0.4, 1}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
	cam := Camera{position = {0, 0, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

	testing.expect(t, scene_given(r, {backdrop, wide_block, thin_wire, reactive_patch}, nil, sun, {sky = {0.2, 0.2, 0.2}}))
	for _ in 0 ..< 16 {
		if !testing.expect(t, renderer_frame(f.renderer, {camera = cam}), r.error) {return}
	}

	frames_buf := make([]f16, W * H)
	defer delete(frames_buf)
	color_buf := make([]f16, W * H * 4)
	defer delete(color_buf)
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	testing.expect(t, taa_read_color(t, &f, color_buf))

	// Reactive patch keeps low frame count (< 3 frames) even when still.
	reactive_px := taa_project(r, cam, {1.4, 0, 1.0})
	reactive_frames := f32(frames_buf[reactive_px.y * W + reactive_px.x])
	testing.expectf(t, reactive_frames < 3.0, "reactive additive surface stays responsive: %f frames", reactive_frames)

	// Thin wire remains visible in the center column (red > blue).
	wire_red := f32(0)
	for dx in -2 ..= 2 {
		px := W / 2 + dx
		r_ch := f32(color_buf[((H / 2) * W + px) * 4 + 0])
		b_ch := f32(color_buf[((H / 2) * W + px) * 4 + 2])
		wire_red = max(wire_red, r_ch - b_ch)
	}
	testing.expectf(t, wire_red > 0.1, "thin foreground wire stays visible across TAA jitter: red-blue=%f", wire_red)

	// Move the wide occluder out of the way: uncovered pixel must reset
	// history (taa_frames ~= 1.0) and reveal the blue backdrop immediately.
	uncovered_px := taa_project(r, cam, {-1.2, 0, 1.5})
	wide_block.transform = taa_trs({-10.0, 0, 1.5}, {1.6, 1.6, 0.2})
	testing.expect(t, scene_given(r, {backdrop, wide_block, thin_wire, reactive_patch}, nil, sun, {sky = {0.2, 0.2, 0.2}}))
	if !testing.expect(t, renderer_frame(f.renderer, {camera = cam}), r.error) {return}
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	testing.expect(t, taa_read_color(t, &f, color_buf))

	uncovered_frames := f32(frames_buf[uncovered_px.y * W + uncovered_px.x])
	uncovered_g := f32(color_buf[(uncovered_px.y * W + uncovered_px.x) * 4 + 1])
	uncovered_b := f32(color_buf[(uncovered_px.y * W + uncovered_px.x) * 4 + 2])
	testing.expectf(t, uncovered_frames <= 1.5, "wide occluder disocclusion resets history frames: %f", uncovered_frames)
	testing.expectf(t, uncovered_b > uncovered_g * 1.5, "uncovered backdrop shows immediately without green ghosting: g=%f b=%f", uncovered_g, uncovered_b)

	// Part B: Moving shadow caster triggers direct_marks reset on static floor.
	floor_inst := Instance_Desc{object_id = 10, mesh = plain_mesh, transform = taa_trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}}
	caster_inst := Instance_Desc{object_id = 11, mesh = plain_mesh, transform = taa_trs({0, 1.5, 0}, {2.5, 0.2, 2.5}), tint = {0.5, 0.5, 0.5}}
	shadow_sun := Sun_Desc{direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
	shadow_cam := Camera{position = {0, 7, 6}, forward = {0, -7, -6}, up = {0, 1, 0}, fov_y = 55, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

	testing.expect(t, scene_given(r, {floor_inst, caster_inst}, nil, shadow_sun, {sky = {0, 0, 0}}))
	for _ in 0 ..< 24 {
		if !testing.expect(t, renderer_frame(f.renderer, {camera = shadow_cam}), r.error) {return}
	}
	under_px := taa_project(r, shadow_cam, {0, 0.01, 0.2})
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	before_shadow_frames := f32(frames_buf[under_px.y * W + under_px.x])
	testing.expectf(t, before_shadow_frames > 15, "static floor under shadow accumulates still history: %f", before_shadow_frames)

	// Move caster away: direct_marks suppresses still accumulation so frames drop <= 10.5.
	caster_inst.transform = taa_trs({8, 1.5, 0}, {2.5, 0.2, 2.5})
	testing.expect(t, scene_given(r, {floor_inst, caster_inst}, nil, shadow_sun, {sky = {0, 0, 0}}))
	if !testing.expect(t, renderer_frame(f.renderer, {camera = shadow_cam}), r.error) {return}
	testing.expect(t, taa_read_frames(t, &f, frames_buf))
	after_shadow_frames := f32(frames_buf[under_px.y * W + under_px.x])
	testing.expectf(t, after_shadow_frames <= 10.5, "direct_marks drops shadow-changed pixel out of still accumulation: %f", after_shadow_frames)

	taa_expect_clean(t, f.device)
}
