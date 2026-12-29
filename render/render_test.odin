package mirai_render

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// 0.6 scene-linear units per render unit: the exposure the bounds of the light
// tests against their reference were set with.
TUNED_EXPOSURE :: Exposure{mode = .Manual, ev100 = 1.263034 + EXPOSURE_BIAS, own = true}

@(private = "file")
expect_clean :: proc(t: ^testing.T, d: ^rhi.Device) {
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(d), rhi.device_validation_message(d))
}

// Unit cube centered at the origin with outward face normals (24 vertices).
// Every face spans the whole texture: u along the first tangent axis, v
// against the second one, so the top of the image is where that axis ends.
@(private = "file")
cube_mesh :: proc(albedo: Vec3 = {1, 1, 1}, material: Material_Handle = 0) -> ([24]Mesh_Vertex, [36]u32) {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	normals := [6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	uv_corners := [4]Vec2{{0, 1}, {1, 1}, {1, 0}, {0, 0}}
	for n, face in normals {
		// Two tangent axes so that (u x v) == n for counter-clockwise winding.
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		corners := [4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}
		for c, i in corners {vertices[face * 4 + i] = {position = c * 0.5, normal = n, uv = uv_corners[i], color = albedo, material = material}}
		base := u32(face * 4)
		quad := [6]u32{base, base + 1, base + 2, base, base + 2, base + 3}
		for q, i in quad {indices[face * 6 + i] = q}
	}
	return vertices, indices
}

@(private = "file")
trs :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

// A deformable whose vertices are those of its mesh at rest moved along x by
// x, written by sway_write in the geometry stage of a frame.
@(private = "file")
Sway :: struct {pose: Pose_Handle, x: f32}

@(private = "file")
sway_write :: proc(s: ^Stage_Pass, user: rawptr) {
	sway := (^Sway)(user)
	r := s.pass.r
	written, rest, count, _, known := deformable_vertices(r, sway.pose)
	if !known {return}
	vertices, at := rhi.frame_alloc_typed(r.device, Gpu_Posed_Vertex, int(count))
	if vertices == nil {return}
	copy(vertices, ([^]Gpu_Posed_Vertex)(&r.scene.vertices[rest])[:count])
	for &v in vertices {v.position.x += sway.x}
	rhi.cmd_copy_buffer(s.pass.cmd, at.buffer, at.offset, r.scene.vertex_buffer, u64(written) * 4, u64(count) * size_of(Gpu_Posed_Vertex))
}

// What the maps of the last view drew in the last frame (Shadow_Stats), and
// of them each level of the sun (Shadow_Map_Stats).
@(private = "file")
shadow_stats :: proc(t: ^testing.T, r: ^Renderer) -> (stats: Shadow_Stats, rows: [abi.SHADOW_SUN_MAPS]Shadow_Map_Stats) {
	rhi.device_wait_idle(r.device)
	read: [1]Shadow_Stats
	testing.expect(t, rhi.buffer_read_slice(r.device, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow)), read[:]))
	testing.expect(t, rhi.buffer_read_slice(r.device, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow_rows)), rows[:]))
	return read[0], rows
}

// The instances a map drew, of every kind.
@(private = "file")
shadow_casters :: proc(row: Shadow_Map_Stats) -> (count: u32) {
	for n in row.instances {count += n}
	return
}

// The frame as captured, and whether two of them are alike but for a
// thousandth of their values.
@(private = "file")
shadow_frame_read :: proc(t: ^testing.T, r: ^Renderer) -> []u8 {
	rhi.device_wait_idle(r.device)
	pixels, _, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	return pixels
}
@(private = "file")
shadow_frames_alike :: proc(a, b: []u8) -> (differ: int, alike: bool) {
	if len(a) != len(b) || len(a) == 0 {return len(a), false}
	for v, k in a {if abs(int(v) - int(b[k])) > 2 {differ += 1}}
	return differ, differ * 1000 <= len(a)
}

@(private = "file")
project :: proc(r: ^Renderer, c: Camera, p: Vec3) -> [2]int {
	view, proj, _ := camera_matrices(c, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{p.x, p.y, p.z, 1}
	ndc := clip.xy / clip.w
	return {int((ndc.x * 0.5 + 0.5) * f32(r.targets.output_width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.output_height))}
}

@(private = "file")
pixel :: proc(pixels: []u8, width: int, p: [2]int) -> [3]f32 {
	i := (p.y * width + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

@(private = "file")
Cube_Fixture :: struct {
	using base: Fixture,
	cube:       Mesh_Handle,
}

@(private = "file")
cube_fixture_init :: proc(t: ^testing.T, f: ^Cube_Fixture, width, height: u32, settings: Settings, programs := false, reference := Reference_Set{}, loc := #caller_location) -> bool {
	if !fixture_init(t, f, width, height, settings, programs = programs, reference = reference, loc = loc) {return false}
	vertices, indices := cube_mesh()
	handle, added := mesh_add(f.renderer, vertices[:], indices[:])
	testing.expect(t, added)
	f.cube = handle
	return true
}

@(private = "file")
test_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	s.probe_budget = 4096
	s.probe_rays = 64
	s.probe_grid, s.probe_cascades = 8, 2
	s.probe_spacing = 1.5
	return s
}

@(test)
render_sun_shadow_is_ray_traced :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 192, 128, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
	}
	scene_given(r, instances, nil, {direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.3, 0.4, 0.6}})
	camera := Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	// Floor right under the slab is in shadow; far from it the floor is lit.
	// From this camera the slab hides the back half of its shadow, so sample
	// the visible front part (z = 0.8 lies under the slab, which ends at 1).
	shadow := pixel(pixels, w, project(r, camera, {0, 0.001, 0.8}))
	lit := pixel(pixels, w, project(r, camera, {3.5, 0.001, 2.5}))
	testing.expectf(t, lit[0] > shadow[0] + 40, "lit floor %v must be brighter than the shadowed floor %v", lit, shadow)
	testing.expect(t, r.stats.instances == 2)
	expect_clean(t, f.device)
}

// A slab without shadows is drawn and lets the sun through: the floor under
// it is lit as without it, by each tracer. It stops casting in a change of
// the scene, which takes it out of the maps the frames before drew.
@(test)
render_a_mesh_without_shadows_lets_the_sun_through :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 192, 128, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}}
	slab := Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}}
	sun := Sun_Desc{direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	sky := Environment{sky = {0.3, 0.4, 0.6}}
	camera := Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	under, top := project(r, camera, {0, 0.001, 0.8}), project(r, camera, {0, 1.6, 0})
	for mode in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, mode) {continue}
		applied := r.settings
		applied.trace_mode = mode
		testing.expect(t, renderer_apply_settings(r, applied))
		// Without the slab, with it, and with it given again without shadows.
		lit, seen: [3]Vec3
		for k in 0 ..< 3 {
			switch k {
			case 0: testing.expect(t, scene_given(r, {floor}, nil, sun, sky), r.error)
			case 1: testing.expect(t, scene_given(r, {floor, slab}, nil, sun, sky), r.error)
			case 2:
				shadowless := slab
				shadowless.shadowless = true
				testing.expect(t, scene_update(r, 1, {shadowless}), r.error)
			}
			for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
			rhi.device_wait_idle(f.device)
			pixels, w, _, ok := golden_capture(r)
			if !testing.expect(t, ok, r.error) {return}
			lit[k], seen[k] = pixel(pixels, w, under), pixel(pixels, w, top)
			delete(pixels)
		}
		testing.expectf(t, lit[1].x + 40 < lit[0].x, "%v: the slab shades the floor: %v under it, %v without it", mode, lit[1], lit[0])
		testing.expectf(t, abs(lit[2].x - lit[0].x) < 12, "%v: the slab without shadows lets the sun through: %v under it, %v without it", mode, lit[2], lit[0])
		testing.expectf(t, abs(seen[2].x - seen[1].x) < 4 && abs(seen[2].x - seen[0].x) > 20, "%v: the slab without shadows is drawn: %v, %v with them, %v without the slab", mode, seen[2], seen[1], seen[0])
	}
	expect_clean(t, f.device)
}

// The border of a shadow of a map is evenly soft: as wide where it falls far
// from its caster as at its foot, no narrower than its filter shows and as
// wide as the light is, a wider sun casting a softer one.
@(test)
render_a_soft_shadow_is_as_wide_far_from_its_caster_as_near_it :: proc(t: ^testing.T) {
	// A wall 4 m tall under a sun 45 degrees high: the side of its shadow runs
	// from the foot of the wall, where the caster touches the floor, to 4 m
	// away, where the caster is the top of the wall, 5.7 m up the ray.
	// Metres across the side of the shadow over which the floor goes from 10 % to 90 % of its light.
	penumbra :: proc(r: ^Renderer, camera: Camera, pixels: []u8, w: int, x: f32) -> (width, dark, lit: f32) {
		dark = pixel(pixels, w, project(r, camera, {x, 0.001, 2.0}))[0]
		lit = pixel(pixels, w, project(r, camera, {x, 0.001, 4.0}))[0]
		for i in 0 ..< 100 {
			v := pixel(pixels, w, project(r, camera, {x, 0.001, 2.0 + 0.02 * f32(i)}))[0]
			if v > dark + 0.1 * (lit - dark) && v < dark + 0.9 * (lit - dark) {width += 0.02}
		}
		return
	}
	widths: [2]f32
	for radius, k in ([2]f32{0.0125, 0.05}) {
		f: Cube_Fixture
		settings := test_settings()
		settings.sun_radius = radius
		settings.gi_enabled = false
		settings.taa = false
		if !cube_fixture_init(t, &f, 256, 192, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}},
			{object_id = 2, mesh = f.cube, transform = trs({0, 2, 0}, {0.2, 4, 6}), tint = {0.5, 0.5, 0.5}},
		}
		scene_given(r, instances, nil, {direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0, 0, 0}})
		camera := Camera{position = {-2, 7, 0.001}, forward = {0, -7, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		pixels := shadow_frame_read(t, r)
		defer delete(pixels)
		near, near_dark, near_lit := penumbra(r, camera, pixels, 256, -0.5)
		far, far_dark, far_lit := penumbra(r, camera, pixels, 256, -3.5)
		testing.expectf(t, near_lit > near_dark + 40 && far_lit > far_dark + 40, "sun of %v: the wall casts a shadow: %f to %f near it, %f to %f far from it", radius, near_dark, near_lit, far_dark, far_lit)
		testing.expectf(t, near > 0.03 && far > 0.03 && abs(far - near) <= 0.35 * max(far, near) + 0.04, "sun of %v: the border of the shadow is %f m wide at the foot of the wall and %f m far from it", radius, near, far)
		widths[k] = 0.5 * (near + far)
		expect_clean(t, f.device)
	}
	// The radius of the disc is the angle of the sun over SHADOW_SUN_SOFT metres: 0.05 and 0.2 m.
	testing.expectf(t, widths[1] > 1.8 * widths[0] && widths[1] > 0.2 && widths[1] < 0.9, "a wider sun casts a softer shadow: %f m against %f m", widths[1], widths[0])
}

@(test)
render_soft_shadow_leaves_with_its_caster :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 128, 96, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
	}
	sun := Sun_Desc{direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, instances, nil, sun, {sky = {0, 0, 0}})
	camera := Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	under, beside := Vec3{0, 0.001, 0.8}, Vec3{3.5, 0.001, 2.5}
	read :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera, p: Vec3) -> f32 {
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(f.renderer)
		testing.expect(t, ok, f.renderer.error)
		if !ok {return 0}
		defer delete(pixels)
		return pixel(pixels, w, project(f.renderer, camera, p))[0]
	}
	for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	shadowed, lit := read(t, &f, camera, under), read(t, &f, camera, beside)
	testing.expectf(t, lit > shadowed + 40, "the slab shades the floor under it: %f against %f", shadowed, lit)
	// Above the light's near plane the slab still lies on the same rays to the floor.
	camera.far = 16
	instances[1].transform = trs({2, 40, 0.8}, {2, 0.2, 2})
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0, 0, 0}}))
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	clamped := read(t, &f, camera, under)
	testing.expectf(t, lit > clamped + 40, "a near-clamped caster shades the floor: %f against %f", clamped, lit)
	// The slab goes: its shadow has no history to fade from.
	scene_given(r, instances[:1], nil, sun, {sky = {0, 0, 0}})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	after := read(t, &f, camera, under)
	testing.expectf(t, after > lit - 12, "the frame after its caster is gone the floor has its light: %f of %f", after, lit)
	expect_clean(t, f.device)
}

// Requesting a direct-light readback leaves visibility lighting unchanged.
// Sun-only views read their atlas without allocating light points. Local
// shadow casters and orthographic cameras consume the sampled light points.
@(test)
render_visibility_light_is_stable_with_and_without_direct_readback :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa, settings.detail_rays = false, false
	if !cube_fixture_init(t, &f, 256, 160, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {16, 0.2, 16}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
		{object_id = 3, mesh = f.cube, transform = trs({-3, 1.5, -1}, {0.3, 3, 0.3}), tint = {0.5, 0.5, 0.5}},
		{object_id = 4, mesh = f.cube, transform = trs({3, 0.15, 2}, {0.2, 0.3, 0.2}), tint = {0.5, 0.5, 0.5}},
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	small := Light_Desc{position = {3.3, 0.5, 2.2}, color = {1, 0.8, 0.6}, intensity = 4 * math.PI, range = 0.6, radius = 0.05, indirect = 1, scattering = 1}
	wide := Light_Desc{position = {2, 3, 1}, color = {0.6, 0.8, 1}, intensity = 30 * math.PI, range = 10, radius = 0.4, indirect = 1, scattering = 1}
	camera := Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	above := Camera{position = {0, 10, 0.001}, forward = {0, -10, -0.001}, up = {0, 0, -1}, near = 0.05, far = 100, projection = .Orthographic, height = 12, exposure = UNIT_EXPOSURE}
	Taken :: struct {image: []u8, direct, points: [dynamic]u8}
	take :: proc(t: ^testing.T, f: ^Cube_Fixture, frame: Frame_Desc, read, points: bool, loc := #caller_location) -> (taken: Taken) {
		r := f.renderer
		_, plan := view_plan(r, 0, true)
		if read {plan.custom_uses += {.Direct}} else {plan.custom_uses -= {.Direct}}
		testing.expect(t, renderer_frame(r, frame), r.error, loc = loc)
		rhi.device_wait_idle(f.device)
		image, _, _, ok := golden_capture(r, context.temp_allocator)
		testing.expect(t, ok, r.error, loc = loc)
		taken.image = image
		taken.direct.allocator, taken.points.allocator = context.temp_allocator, context.temp_allocator
		views := []View_State{r.main} if len(frame.views) == 0 else r.views[:r.view_count]
		for &view in views {
			v := &view.targets
			testing.expect_value(t, v.direct != 0, read, loc = loc)
			if read {
				start := len(taken.direct)
				resize(&taken.direct, start + int(v.width * v.height) * 8)
				testing.expect(t, rhi.texture_read(f.device, v.direct, taken.direct[start:]), loc = loc)
			}
			testing.expect_value(t, v.direct_points != 0, points, loc = loc)
			if !points {continue}
			count := int(groups(v.width, v.direct_scale) * groups(v.height, v.direct_scale))
			at := len(taken.points)
			resize(&taken.points, at + count * 8)
			testing.expect(t, rhi.texture_read(f.device, v.direct_points, taken.points[at:]), loc = loc)
		}
		return
	}
	compare :: proc(t: ^testing.T, f: ^Cube_Fixture, frame: Frame_Desc, points: bool, what: string) {
		a := take(t, f, frame, true, points)
		b := take(t, f, frame, true, points)
		c := take(t, f, frame, false, points)
		testing.expectf(t, slice.equal(a.direct[:], b.direct[:]), "%s: direct light changed across identical frames", what)
		for other in ([2]Taken{b, c}) {
			testing.expectf(t, slice.equal(a.image, other.image), "%s: display changed", what)
			testing.expectf(t, slice.equal(a.points[:], other.points[:]), "%s: local points changed", what)
		}
	}
	plain := wide
	plain.shadowless = true
	Case :: struct {what: string, lights: []Light_Desc, sun: Sun_Desc, frame: Frame_Desc, sun_radius: f32}
	views := []Frame_View{{camera = camera, rect = {0, 0, 160, 160}}, {camera = camera, rect = {160, 0, 96, 160}}}
	cases := []Case{
		{what = "the sun alone", sun = sun, frame = {camera = camera}},
		{what = "a shadowless lamp with sun", lights = {plain}, sun = sun, frame = {camera = camera}},
		{what = "a wide light alone", lights = {wide}, frame = {camera = camera}},
		{what = "a small light with sun", lights = {small}, sun = sun, frame = {camera = camera}},
		{what = "wide penumbrae", lights = {small, wide}, sun = sun, frame = {camera = camera}, sun_radius = 0.1},
		{what = "a view without maps", lights = {small}, sun = sun, frame = {camera = above}},
		{what = "two views", lights = {small}, sun = sun, frame = {views = views}},
	}
	slid := make([dynamic]Case, context.temp_allocator)
	append(&slid, ..cases)
	for k in 0 ..< 16 {
		at := Vec3{0.25 * f32(k) - 2, 9, 0.25 * f32(k) - 2}
		append(&slid, Case{what = "penumbrae while moving", lights = {wide}, sun = sun, frame = {camera = {position = at, forward = {0, -9, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}}, sun_radius = 0.1})
	}
	cases = slid[:]
	for size, round in ([3][2]u32{{256, 160}, {200, 120}, {201, 123}}) {
		renderer_resize(r, size.x, size.y)
		for c in cases {
			// The second round makes the targets of a view again at another size.
			if round == 1 && (len(c.lights) != 1 || len(c.frame.views) > 0) {continue}
			if round == 2 && (len(c.lights) != 0 || len(c.frame.views) > 0) {continue}
			r.settings.sun_radius = c.sun_radius if c.sun_radius != 0 else SUN_RADIUS
			testing.expect(t, scene_given(r, instances, c.lights, c.sun, {sky = {0, 0, 0}}))
			for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, c.frame), r.error)}
			points := c.frame.camera.projection == .Orthographic
			for lamp in c.lights {points ||= !lamp.shadowless}
			compare(t, &f, c.frame, points, c.what)
		}
	}
	// Mixed layers and a shadowless lamp use the same sun atlas.
	leaf := DEFAULT_MATERIAL
	leaf.diffuse_transmission = {weight = 0.5, color = {1, 0.5, 0.25}}
	testing.expect(t, materials_set(r, {leaf}))
	instances[1].material = 1
	wide.shadowless = true
	testing.expect(t, scene_given(r, instances, {wide}, sun, {}))
	renderer_resize(r, 201, 123)
	for view in ([2]Camera{camera, above}) {
		frame := Frame_Desc{camera = view}
		for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, frame), r.error)}
		compare(t, &f, frame, view.projection == .Orthographic, "mixed layers")
	}
	expect_clean(t, f.device)
}

// Local shadows follow the light and the casters in the frame they move.
@(test)
render_shadow_maps_follow_what_moves_in_its_frame :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// A slab 1.5 m under a light 3 m up shades the floor twice as far from under the light as it is.
	slab :: proc(x: f32) -> Mat4 {return trs({x, 1.5, 0}, {1, 0.2, 1})}
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {16, 0.2, 16}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = slab(-1), tint = {0.5, 0.5, 0.5}},
	}
	light := Light_Desc{position = {0, 3, 0}, color = {1, 1, 1}, intensity = 30 * math.PI, range = 14, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances, []Light_Desc{light}, {}, {}))
	camera := Camera{position = {0, 9, 0.001}, forward = {0, -9, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// After one frame, the floor at `dark` is in shadow and the one as far from the light at `lit` is not.
	expect_shadow :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera, dark, lit: f32, what: string, loc := #caller_location) {
		r := f.renderer
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error, loc = loc)
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error, loc = loc)
		if !ok {return}
		defer delete(pixels)
		shaded, open := pixel(pixels, w, project(r, camera, {dark, 0.001, 0}))[0], pixel(pixels, w, project(r, camera, {lit, 0.001, 0}))[0]
		testing.expectf(t, open > 40 && shaded < 0.5 * open, "%s: the floor at %v has %f against %f at %v", what, dark, shaded, open, lit, loc = loc)
	}
	for _ in 0 ..< 8 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	expect_shadow(t, &f, camera, -2, 2, "still")
	moved := []u32{1}
	testing.expect(t, scene_move(r, moved, []Mat4{slab(1)}))
	expect_shadow(t, &f, camera, 2, -2, "moved once")
	for k in 0 ..< 4 {
		x := f32(-1) if k % 2 == 0 else 1
		testing.expect(t, scene_move(r, moved, []Mat4{slab(x)}))
		expect_shadow(t, &f, camera, 2 * x, -2 * x, "moving")
	}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	expect_shadow(t, &f, camera, 2, -2, "stopped")
	// The light 1 m to the side: the slab at 1 shades the floor at 3, which
	// the light lit as it lit the floor at -1.
	light.position = {-1, 3, 0}
	testing.expect(t, scene_light_update(r, 0, light))
	expect_shadow(t, &f, camera, 3, -5, "the light moved")
	// More casters move than fit the list of changes.
	many: [301]Instance_Desc
	many[0] = instances[0]
	place :: proc(k: int, shift: f32) -> Mat4 {return trs({f32(k % 20) * 0.4 - 3.8 + shift, 1.2, f32(k / 20) * 0.4 - 3}, {0.15, 0.1, 0.15})}
	for k in 1 ..< len(many) {many[k] = {object_id = u64(k + 1), mesh = f.cube, transform = place(k - 1, 0), tint = {0.5, 0.5, 0.5}}}
	light.position = {0, 3, 0}
	testing.expect(t, scene_given(r, many[:], []Light_Desc{light}, {}, {}))
	indices: [300]u32
	moves: [300]Mat4
	for k in 0 ..< 4 {
		for &index, i in indices {index, moves[i] = u32(i + 1), place(i, 0.05 * f32(k % 2))}
		testing.expect(t, scene_move(r, indices[:], moves[:]))
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	}
	// One caster among them moves once more, and nothing after it.
	testing.expect(t, scene_move(r, {150}, {place(149, 0.1)}))
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	drawn, _ := shadow_stats(t, r)
	testing.expectf(t, drawn.maps == 0 && drawn.clusters == 0, "one caster of 300 moved and the light drew %d maps, %d clusters", drawn.maps, drawn.clusters)
	kept := shadow_frame_read(t, r)
	defer delete(kept)
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	still, _ := shadow_stats(t, r)
	testing.expectf(t, still.maps == 0 && still.clusters == 0, "nothing moved and the light drew %d maps, %d clusters", still.maps, still.clusters)
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	whole := shadow_frame_read(t, r)
	defer delete(whole)
	differ, alike := shadow_frames_alike(kept, whole)
	testing.expectf(t, alike, "%d of %d values changed across still frames", differ, len(kept))
	expect_clean(t, f.device)
}

// A skinned caster whose pose changes while its instance stays, after both
// moved together, among other poses that change in the same frames: its
// shadow follows its pose in the frame the pose changes, as it follows a
// caster that moves.
@(test)
render_shadow_maps_follow_a_pose_in_its_frame :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	vertices, indices := cube_mesh()
	source, origins, added := test_mesh_add(r, vertices[:], indices[:])
	if !testing.expect(t, added) {return}
	given: [len(vertices)]Skin_Influence
	for &influence in given {influence = test_two_joints(0)}
	// Another pose, made first, that changes in every frame too, far from the slab.
	other, made := skin_create(r, source, test_by_cluster(origins, given[:]), 2)
	if !testing.expect(t, made, r.error) {return}
	skin, created := skin_create(r, source, test_by_cluster(origins, given[:]), 2)
	if !testing.expect(t, created, r.error) {return}
	// The slab 1.5 m under a light 3 m up, placed by its instance at `at` and
	// moved from there along x by its pose.
	place :: proc(at: f32) -> Mat4 {return trs({at, 1.5, 0}, {1, 0.2, 1})}
	pose :: proc(r: ^Renderer, skin: Pose_Handle, x: f32) -> bool {
		shift := Mat4(1)
		shift[0, 3] = x
		palette := [2]Mat4{shift, shift}
		return skin_update(r, skin, palette[:])
	}
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {16, 0.2, 16}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = source, pose = skin, transform = place(0), tint = {0.5, 0.5, 0.5}},
		{object_id = 3, mesh = source, pose = other, transform = trs({0, 0.5, -6}, {0.3, 0.3, 0.3}), tint = {0.5, 0.5, 0.5}},
	}
	light := Light_Desc{position = {0, 3, 0}, color = {1, 1, 1}, intensity = 30 * math.PI, range = 14, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances, []Light_Desc{light}, {}, {}))
	camera := Camera{position = {0, 9, 0.001}, forward = {0, -9, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	frame := 0
	// The other pose changes; after the frame, the floor at `dark` is in
	// shadow and the one as far from the light at `lit` is not.
	expect_shadow :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera, other: Pose_Handle, frame: ^int, dark, lit: f32, what: string, loc := #caller_location) {
		r := f.renderer
		frame^ += 1
		testing.expect(t, pose(r, other, 0.1 * f32(frame^ % 2)), loc = loc)
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error, loc = loc)
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error, loc = loc)
		if !ok {return}
		defer delete(pixels)
		shaded, open := pixel(pixels, w, project(r, camera, {dark, 0.001, 0}))[0], pixel(pixels, w, project(r, camera, {lit, 0.001, 0}))[0]
		testing.expectf(t, open > 40 && shaded < 0.5 * open, "%s, frame %d: the floor at %v has %f against %f at %v", what, frame^, dark, shaded, open, lit, loc = loc)
	}
	testing.expect(t, pose(r, skin, -1))
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	expect_shadow(t, &f, camera, other, &frame, -2, 2, "still")
	// It walks: the instance moves, and the pose with it.
	for k in 0 ..< 6 {
		at := 0.05 * f32(k + 1)
		testing.expect(t, scene_move(r, {1}, {place(at)}))
		x := f32(-1) if k % 2 == 0 else 1
		testing.expect(t, pose(r, skin, x - at))
		expect_shadow(t, &f, camera, other, &frame, 2 * x, -2 * x, "walking")
	}
	// It stops: the instance stays, and the pose goes on.
	at, x := f32(0.3), f32(-1)
	for _ in 0 ..< 8 {
		x = -x
		testing.expect(t, pose(r, skin, x - at))
		expect_shadow(t, &f, camera, other, &frame, 2 * x, -2 * x, "posed in place")
	}
	// Its pose stays: the shadow stays where it was last posed.
	for _ in 0 ..< 4 {expect_shadow(t, &f, camera, other, &frame, 2 * x, -2 * x, "still again")}
	// Local rays need no maps even for skinned shadows.
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	drawn, _ := shadow_stats(t, r)
	testing.expectf(t, drawn.maps == 0, "still poses: %d maps drawn again", drawn.maps)
	expect_clean(t, f.device)
}

// A batch of a deformable whose vertices move each frame: the levels of the
// sun, drawn again every frame, shade where it is in the frame it moves; the
// rays of a local light meet the batch at rest.
@(test)
render_a_swaying_batch_shades_where_it_is :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {16, 0.2, 16}), tint = {0.8, 0.8, 0.8}}
	light := Light_Desc{position = {0, 2, 0}, color = {1, 1, 1}, intensity = 15 * math.PI, range = 14, indirect = 1, scattering = 1}
	sun := Sun_Desc{direction = {0, 1, 0.01}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	// From beside the slab, which hides none of its shadow.
	camera := Camera{position = {0, 1.6, 1.2}, forward = {0, -1.6, -1.2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for of_sun in ([]bool{true, false}) {
		testing.expect(t, scene_given(r, {floor}, nil if of_sun else []Light_Desc{light}, sun if of_sun else {}, {sky = {0, 0, 0}}))
		pose, made := deformable_create(r, f.cube)
		if !testing.expect(t, made) {return}
		defer pose_remove(r, pose)
		batch, problem := batch_set(r, 0, 0, {mesh = f.cube, pose = pose, tint = 0.5, flags = {.Casts_Shadow, .Ray_Visible}, sway = 0.6}, {batch_instance({0, 1, 0}, 1, {1, 0.2, 1})})
		if !testing.expectf(t, problem == "", "%s", problem) {return}
		defer batch_remove(r, batch)
		sway := Sway{pose = pose}
		for k in 0 ..< 8 {
			sway.x = f32(-0.4) if k % 2 == 0 else 0.4
			low, high, _ := mesh_bounds(r, f.cube)
			testing.expect(t, deformable_update(r, pose, low - 0.6, high + 0.6))
			testing.expect(t, frame_node(r, {stage = .Geometry, name = "sway_write", record = sway_write, user = &sway}))
			testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
			if k < 4 {continue}
			pixels := shadow_frame_read(t, r)
			defer delete(pixels)
			at :: proc(r: ^Renderer, pixels: []u8, camera: Camera, x: f32) -> f32 {return pixel(pixels, 192, project(r, camera, {x, 0.001, 0}))[0]}
			if of_sun {
				// Straight under where it is: the sun stands overhead.
				shaded, open := at(r, pixels, camera, sway.x), at(r, pixels, camera, sway.x - math.sign(sway.x) * 1.4)
				testing.expectf(t, open > 40 && shaded < 0.5 * open, "frame %d: the floor under where it sways has %f against %f where it was", k, shaded, open)
			} else {
				shaded, open := at(r, pixels, camera, 0), at(r, pixels, camera, 3.5 * sway.x)
				testing.expectf(t, open > 40 && shaded < 0.5 * open, "frame %d: the floor under its rest has %f against %f where it sways", k, shaded, open)
			}
		}
	}
	expect_clean(t, f.device)
}

// A batch casts into the maps as far as the view draws it: past its cull
// distance from the eye its shadow is gone too; the eye that comes near
// brings it back, and the one that goes away takes it, each in the frame it
// moves.
@(test)
render_a_batch_casts_no_shadow_past_its_cull_distance :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {200, 0.2, 200}), tint = {0.8, 0.8, 0.8}}
	sun := Sun_Desc{direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, {floor}, nil, sun, {sky = {0, 0, 0}}), r.error)
	batch, problem := batch_set(r, 0, 0, {mesh = f.cube, tint = 0.5, flags = {.Casts_Shadow, .Ray_Visible}, fade_distance = 25, cull_distance = 30}, {batch_instance({0, 1.5, 0}, 1, {2, 0.2, 2})})
	if !testing.expectf(t, problem == "", "%s", problem) {return}
	defer batch_remove(r, batch)
	far := Camera{position = {0, 20, 45}, forward = {0, -20, -45}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	near := Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// The floor under the slab and beside it, after a frame from the camera.
	floor_at :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera) -> (under, beside: f32) {
		r := f.renderer
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(r)
		if !testing.expect(t, ok, r.error) {return}
		defer delete(pixels)
		return pixel(pixels, w, project(r, camera, {0, 0.001, 0.5}))[0], pixel(pixels, w, project(r, camera, {4, 0.001, 0.5}))[0]
	}
	for _ in 0 ..< 8 {testing.expect(t, renderer_frame(r, {camera = far}), r.error)}
	under, beside := floor_at(t, &f, far)
	testing.expectf(t, beside > 40 && abs(under - beside) < 12, "past its cull distance the slab casts no shadow: %f under it, %f beside it", under, beside)
	// The slab's nearest corner is 27.6 m away, halfway through its 25-30 m fade.
	middle := far
	middle.position = {0, 16, 24.5}
	middle.forward = -middle.position
	under, beside = floor_at(t, &f, middle)
	testing.expectf(t, under > 0.3 * beside && under < 0.95 * beside,
		"within its fade the slab casts a partial shadow: %f under it, %f beside it", under, beside)
	for k in 0 ..< 2 {
		under, beside = floor_at(t, &f, near)
		testing.expectf(t, beside > 40 && under < 0.5 * beside, "round %d, the eye near: the slab shades the floor under it, %f against %f", k, under, beside)
		under, beside = floor_at(t, &f, far)
		testing.expectf(t, beside > 40 && abs(under - beside) < 12, "round %d, the eye far again: no shadow stays of the slab, %f under it, %f beside it", k, under, beside)
	}
	expect_clean(t, f.device)
}

// The levels of the sun hold nothing of the frame before: in the frame the
// eye steps, turns around or jumps far, or the sun turns, the image is the one
// the same view gives once it has stood still.
@(test)
render_the_levels_of_the_sun_are_whole_in_the_frame_the_view_or_the_sun_changes :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances: [20]Instance_Desc
	instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {400, 0.2, 400}), tint = {0.8, 0.8, 0.8}}
	for k in 1 ..< len(instances) {
		// Posts around the eye, and the same far from it.
		at := Vec3{f32(k % 3) * 2.3 - 2.3, 0.8, f32((k % 9) / 3) * 2.1 - 3} + (Vec3{0, 0, 0} if k < 10 else Vec3{120, 0, -90})
		instances[k] = {object_id = u64(k + 1), mesh = f.cube, transform = trs(at, {0.3, 1.6, 0.3}), tint = {0.5, 0.5, 0.5}}
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	environment := Environment{sky = {0, 0, 0}}
	testing.expect(t, scene_given(r, instances[:], nil, sun, environment))
	camera := Camera{position = {0, 5, 7}, forward = {0, -5, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 400, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	turned, far, low := camera, camera, sun
	turned.forward = {0, -5, 7}
	far.position += {120, 0, -90}
	low.direction = {-0.9, 0.5, 0.2}
	stepped := camera
	stepped.position.x += 0.37
	cases := []struct {
		name:   string,
		camera: Camera,
		sun:    Sun_Desc,
	}{{"the eye steps", stepped, sun}, {"the eye turns around", turned, sun}, {"the eye jumps far", far, sun}, {"the sun turns", far, low}, {"back at once", camera, sun}}
	for c in cases {
		scene_set_environment(r, c.sun, environment)
		testing.expect(t, renderer_frame(r, {camera = c.camera}), r.error)
		first := shadow_frame_read(t, r)
		defer delete(first)
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = c.camera}), r.error)}
		settled := shadow_frame_read(t, r)
		defer delete(settled)
		differ, alike := shadow_frames_alike(first, settled)
		testing.expectf(t, alike, "%s: %d of %d values of its frame differ from the view standing still", c.name, differ, len(first))
	}
	expect_clean(t, f.device)
}

// How much the levels of the sun draw in the frame the eye walks or turns
// into a view against a frame of the same view standing still, at most, each
// way: the levels are drawn whole either way, so they draw the same.
@(private = "file")
SHADOW_MOVING_FACTOR :: f32(1.05)

// The pool of light of a lamp under a pixel across is left out of the view,
// and one a few pixels across keeps all of its light.
@(test)
render_a_pool_of_light_under_a_pixel_is_left_out :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled, settings.taa = false, false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	camera := Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 400, exposure = UNIT_EXPOSURE}
	// Metres of a pixel on a wall 100 m away: the lamp is in front of the middle of one.
	width := 2 * 100 * math.tan(f32(math.PI) / 6) / 64
	for range in ([2]f32{0.3 * width, 3 * width}) {
		shown: [2]f32
		for least, i in ([2]f32{0, 1}) {
			settings.instance_min_pixels = least
			testing.expect(t, renderer_apply_settings(r, settings))
			wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -100.5}, {200, 200, 1}), tint = 1}
			lamp := Light_Desc{position = {0.5 * width, 0.5 * width, -100 + 0.2 * range}, color = 1, intensity = 0.02 * range * range, range = range, shadowless = true}
			scene_given(r, {wall}, {lamp}, {}, {})
			for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
			rhi.device_wait_idle(f.device)
			pixels, w, _, ok := golden_capture(r)
			testing.expect(t, ok, r.error)
			if !ok {return}
			defer delete(pixels)
			shown[i] = pixel(pixels, w, project(r, camera, {0.5 * width, 0.5 * width, -100}))[1]
		}
		if range < width {testing.expectf(t, shown[0] > 60 && shown[1] < 5, "a pool under a pixel: %v", shown)
		} else {testing.expectf(t, shown[0] > 60 && shown[1] == shown[0], "a pool of six pixels: %v", shown)}
	}
	expect_clean(t, f.device)
}

// A caster of little over a texel of a coarse level leaves nothing the filter
// of the level shows: the level does not draw it, and draws one twice as wide.
@(test)
render_the_coarse_levels_of_the_sun_leave_out_casters_of_a_texel :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled, settings.taa = false, false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The level that reaches 256 m around the eye: 1.3 and 2.6 of its texels across.
	LEVEL :: 6
	texel := 2 * SHADOW_SUN_FIRST * f32(1 << LEVEL) / f32(abi.SHADOW_SUN_SIDE)
	drawn: [2][2]u32
	for width, i in ([2]f32{1.3, 2.6}) {
		instances: [65]Instance_Desc
		instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {400, 0.2, 400}), tint = {0.8, 0.8, 0.8}}
		for k in 1 ..< len(instances) {
			instances[k] = {object_id = u64(k + 1), mesh = f.cube, transform = trs({f32((k - 1) % 16) * 3 - 24, 0.8, f32((k - 1) / 16) * 3 - 190}, {width * texel, 1.6, width * texel}), tint = {0.5, 0.5, 0.5}}
		}
		testing.expect(t, scene_given(r, instances[:], nil, {direction = {0, 1, 0}, color = 1, illuminance = 3, enabled = true}, {}))
		camera := Camera{position = {0, 12, 0}, forward = {0, -0.06, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 400, exposure = UNIT_EXPOSURE}
		for least, j in ([2]f32{0, 1}) {
			settings.instance_min_pixels = least
			testing.expect(t, renderer_apply_settings(r, settings))
			for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
			_, rows := shadow_stats(t, r)
			drawn[i][j] = shadow_casters(rows[LEVEL])
		}
	}
	testing.expectf(t, drawn[0][0] > 32 && drawn[0][1] <= 1, "casters of 1.3 texels: %v", drawn[0])
	testing.expectf(t, drawn[1][0] > 32 && drawn[1][1] == drawn[1][0], "casters of 2.6 texels: %v", drawn[1])
	expect_clean(t, f.device)
}

// The frame a view walks or turns into draws as much of the levels of the sun
// as a frame of the same view standing still, within SHADOW_MOVING_FACTOR: no
// frame draws what another left for it, and none leaves any.
@(test)
render_a_moving_view_draws_as_much_of_the_sun_as_a_still_one :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances: [257]Instance_Desc
	instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {400, 0.2, 400}), tint = {0.8, 0.8, 0.8}}
	for k in 1 ..< len(instances) {
		instances[k] = {object_id = u64(k + 1), mesh = f.cube, transform = trs({f32((k - 1) % 16) * 3 - 24, 0.8, f32((k - 1) / 16) * 3 - 24}, {0.3, 1.6, 0.3}), tint = {0.5, 0.5, 0.5}}
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances[:], nil, sun, {sky = {0, 0, 0}}))
	camera := Camera{position = {0, 1.7, 0}, forward = {0, -0.2, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 400, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	for k in 0 ..< 12 {
		// 1 m a frame, then turning 30 degrees a frame, then a jump across the scene.
		switch {
		case k < 4: camera.position += {0.6, 0, -0.8}
		case k < 10:
			angle := math.to_radians(f32(30 * (k - 3)))
			camera.forward = {math.sin(angle), -0.2, -math.cos(angle)}
		case: camera.position = {f32(k - 9) * 15 - 20, 1.7, 18}
		}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		moving, _ := shadow_stats(t, r)
		for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		still, _ := shadow_stats(t, r)
		testing.expectf(t, still.maps > 0 && still.clusters > 0 && still.raster_triangles > 0, "frame %d: a still view draws its levels: %v", k, still)
		for pair in ([][2]u32{{moving.maps, still.maps}, {moving.instances, still.instances}, {moving.clusters, still.clusters}, {moving.raster_triangles, still.raster_triangles}}) {
			testing.expectf(t, f32(pair[0]) <= SHADOW_MOVING_FACTOR * f32(pair[1]) && f32(pair[1]) <= SHADOW_MOVING_FACTOR * f32(pair[0]), "frame %d: the moving view drew %d (maps %d, instances %d, clusters %d, triangles %d), the same view still %d", k, pair[0], moving.maps, moving.instances, moving.clusters, moving.raster_triangles, pair[1])
		}
		testing.expectf(t, moving.clusters_left == 0, "frame %d: %d clusters left out", k, moving.clusters_left)
	}
	expect_clean(t, f.device)
}

@(test)
render_local_lights_never_allocate_maps_when_lights_or_casters_move :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	cube :: proc(f: ^Cube_Fixture, id: u64, at: Vec3) -> Instance_Desc {return {object_id = id, mesh = f.cube, transform = trs(at, {0.4, 0.4, 0.4}), tint = {0.5, 0.5, 0.5}}}
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {60, 0.2, 60}), tint = {0.8, 0.8, 0.8}},
		cube(&f, 2, {-6, 0.5, 0}), // in the range of the first light
		cube(&f, 3, {6, 0.5, 0}),  // of the second
		cube(&f, 4, {0, 0.5, -20}), // of neither
	}
	lights := []Light_Desc{
		{position = {-6, 2, 0}, color = {1, 1, 1}, intensity = 15 * math.PI, range = 4, indirect = 1, scattering = 1},
		{position = {6, 2, 0}, color = {1, 1, 1}, intensity = 15 * math.PI, range = 4, indirect = 1, scattering = 1},
	}
	testing.expect(t, scene_given(r, instances, lights, {}, {}))
	camera := Camera{position = {0, 9, 9}, forward = {0, -9, -9}, up = {0, 1, 0}, fov_y = 70, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	a := &r.main.targets.shadow_atlas
	moved := lights[1]
	moved.position.z = 0.5
	Change :: enum {None, Caster, Light}
	cases := []struct {
		name:     string,
		change:   Change,
		instance: u32,
	}{
		{"nothing changes", .None, 0},
		{"a caster in the range of the first", .Caster, 1},
		{"a caster in the range of the second", .Caster, 2},
		{"a caster out of every range", .Caster, 3},
		{"the second light moves", .Light, 0},
		{"nothing changes again", .None, 0},
	}
	for c in cases {
		switch c.change {
		case .None:
		case .Caster:
			at := instances[c.instance]
			at.transform[1, 3] += 0.3
			testing.expect(t, scene_move(r, {c.instance}, {at.transform}))
		case .Light:
			testing.expect(t, scene_light_update(r, 1, moved))
		}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		stats, _ := shadow_stats(t, r)
		testing.expectf(t, a.depth == 0 && a.levels == 0 && stats.maps == 0 && stats.clusters == 0, "%s: local light drew maps: %v", c.name, stats)
	}
	// What the renderer reads back is of two frames before.
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for _ in 0 ..< 4 {
			renderer_frame(r, {camera = camera})
			read := renderer_stats(r)
			testing.expectf(t, read.shadow.maps == 0 && read.shadow.clusters == 0, "a still frame drew %d maps", read.shadow.maps)
		}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
	expect_clean(t, f.device)
}

// A caster the camera cannot see still shadows what it can: one behind the
// eye whose shadow falls before it, and one a wall hides whose shadow falls
// beside the wall. The maps cull by their own volume, not by what the view
// draws or what hides it there.
@(test)
render_a_caster_the_camera_cannot_see_shadows_what_it_can :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {60, 0.2, 60}), tint = {0.8, 0.8, 0.8}}
	camera := Camera{position = {0, 1.6, 6}, forward = {0, -0.3, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	cases := []struct {
		name:      string,
		instances: []Instance_Desc,
		toward:    Vec3, // the sun
		dark, lit: Vec3,
	}{
		// A post 4 m tall 3 m behind the eye, the sun behind it: its shadow runs 8 m past it, before the eye.
		{"behind the eye", {floor, {object_id = 2, mesh = f.cube, transform = trs({0, 2, 9}, {0.8, 4, 0.8}), tint = {0.5, 0.5, 0.5}}}, {0, 0.5, 1}, {0, 0.001, 3}, {2.5, 0.001, 3}},
		// A post behind a wall that hides it whole, the sun from the left: its shadow runs out beside the wall.
		{
			"behind a wall",
			{floor, {object_id = 2, mesh = f.cube, transform = trs({0, 1.5, 2}, {3, 3, 0.2}), tint = {0.5, 0.5, 0.5}}, {object_id = 3, mesh = f.cube, transform = trs({0, 1, 0}, {0.5, 2, 0.5}), tint = {0.5, 0.5, 0.5}}},
			{-1, 0.5, 0},
			{3, 0.001, 0},
			{3, 0.001, -1.5},
		},
	}
	for c in cases {
		sun := Sun_Desc{direction = linalg.normalize(c.toward), color = {1, 1, 1}, illuminance = 2 * math.PI, enabled = true, indirect = 1, scattering = 1}
		testing.expect(t, scene_given(r, c.instances, nil, sun, {sky = {0, 0, 0}}))
		// Enough frames for the pyramid of the view to hide what it hides.
		for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		if len(c.instances) > 2 {
			renderer_stats_of_last_frame(r)
			testing.expectf(t, r.stats.visible_instances == 2, "%s: the view draws the floor and the wall alone: %d instances", c.name, r.stats.visible_instances)
		}
		pixels := shadow_frame_read(t, r)
		defer delete(pixels)
		shaded, open := pixel(pixels, 192, project(r, camera, c.dark))[0], pixel(pixels, 192, project(r, camera, c.lit))[0]
		testing.expectf(t, open > 40 && shaded < 0.5 * open, "%s: the floor in its shadow has %f against %f beside it", c.name, shaded, open)
	}
	expect_clean(t, f.device)
}

// The atlas follows the distance the settings give while the view stays: the
// levels are drawn and read in the squares of the new one, so shadows that
// reach farther leave what lies near as it was.
@(test)
render_shadows_stay_where_they_are_when_their_distance_changes :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	settings.sun_distance = 512
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances: [26]Instance_Desc
	instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {200, 0.2, 200}), tint = {0.8, 0.8, 0.8}}
	for k in 1 ..< len(instances) {
		instances[k] = {object_id = u64(k + 1), mesh = f.cube, transform = trs({f32((k - 1) % 5) * 6 - 12, 1, f32((k - 1) / 5) * -8}, {0.8, 2, 0.8}), tint = {0.5, 0.5, 0.5}}
	}
	sun := Sun_Desc{direction = {0.6, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances[:], nil, sun, {sky = {0, 0, 0}}))
	camera := Camera{position = {0, 6, 8}, forward = {0, -0.5, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 400, exposure = UNIT_EXPOSURE}
	first: []u8
	defer delete(first)
	for distance in ([]f32{512, 1024, 2048, 128, 512}) {
		settings.sun_distance = distance
		if !testing.expect(t, renderer_apply_settings(r, settings), r.error) {return}
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		columns, rows := shadow_atlas_shape(shadow_sun_level_count(distance))
		desc := rhi.texture_desc(f.device, r.main.targets.shadow_atlas.depth)
		testing.expectf(t, desc.width == columns * abi.SHADOW_SUN_SIDE && desc.height == rows * abi.SHADOW_SUN_SIDE,
			"%v m: an atlas of %dx%d for %dx%d squares", distance, desc.width, desc.height, columns, rows)
		pixels := shadow_frame_read(t, r)
		if first == nil {first = pixels; continue}
		defer delete(pixels)
		differ, alike := shadow_frames_alike(pixels, first)
		testing.expectf(t, alike, "%v m: %d of %d bytes of the image changed", distance, differ, len(pixels))
	}
	expect_clean(t, f.device)
}

@(test)
render_shadow_receivers_skip_dispatch_only_while_a_blend_covers_every_square :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled, settings.taa = false, false
	if !cube_fixture_init(t, &f, 128, 80, settings) {return}
	defer fixture_destroy(&f)
	r, d := f.renderer, f.device
	rhi.timestamps_want(d, true)
	defer rhi.timestamps_want(d, false)
	sheet := DEFAULT_MATERIAL
	sheet.alpha_mode, sheet.opacity = .Blend, 0.1
	materials_set(r, {DEFAULT_MATERIAL, sheet})
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, material = 1, transform = trs({0, -0.1, 0}, {60, 0.2, 60}), tint = 1},
		{object_id = 2, mesh = f.cube, material = 2, transform = trs({0, 1, 0}, {8000, 0.1, 8000}), tint = 1},
	}
	sun := Sun_Desc{direction = {0, 1, 0}, color = 1, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := Camera{position = {0, 4, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	counts: [3]u32
	for cover, i in ([]bool{false, true, false}) {
		if !testing.expect(t, scene_given(r, instances[:1 + int(cover)], nil, sun, {sky = {0, 0, 0}})) {return}
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		words: [abi.SHADOW_RECEIVER_RAYS]u32
		levels := int(r.main.targets.shadow_atlas.levels)
		if !testing.expect(t, levels > 0 && rhi.buffer_read_slice(d, r.shadow_receivers, 0, words[:])) {return}
		full, any_marked := true, false
		for word in words[:levels * abi.SHADOW_RECEIVER_LEVEL] {
			full &&= word == max(u32)
			any_marked ||= word != 0
		}
		testing.expectf(t, any_marked && full == cover, "sheet %v, full mask %v", cover, full)
		if rhi.device_info(d).features.timestamps {
			timings, measured := rhi.frame_timings_take(d, rhi.frame_number(d) - 1)
			found := false
			for timing in timings {
				if timing.name != "shadow receivers" {continue}
				found = true
				counts[i] = timing.commands.dispatches
			}
			testing.expect(t, measured && found)
		}
	}
	if rhi.device_info(d).features.timestamps {
		// The fill itself can be a dispatch on Metal.
		testing.expectf(t, counts[1] <= 1 && counts[1] < min(counts[0], counts[2]),
			"dispatches before, during and after the sheet: %v", counts)
	}
	expect_clean(t, d)
}

// A caster is drawn into the levels of the sun around where it stands across
// the light, not into every coarser one that holds it: the points of those
// lie past it. It still shades what lies far from the eye along the light,
// which takes the level the caster is in.
@(test)
render_a_caster_is_drawn_into_the_levels_around_it_and_shades_far_along_the_light :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The eye 60 m over the ground, a slab 5 m under it, the sun overhead: the
	// ground under the slab is 60 m from the eye and next to it across the light.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {600, 0.2, 600}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({1.5, 55, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
	}
	sun := Sun_Desc{direction = {0.02, 1, 0.01}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0, 0, 0}}))
	camera := Camera{position = {0, 60, 0.001}, forward = {0.35, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 400, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	pixels := shadow_frame_read(t, r)
	defer delete(pixels)
	// Along the light from the slab, and beside it.
	under := Vec3{1.5, 0.001, 0} - Vec3{0.02, 0, 0.01} * 55
	shaded, open := pixel(pixels, 192, project(r, camera, under))[0], pixel(pixels, 192, project(r, camera, under + {6, 0, 0}))[0]
	testing.expectf(t, open > 40 && shaded < 0.5 * open, "the ground 55 m under the slab has %f against %f beside it", shaded, open)
	// The levels the ground the view sees takes draw the floor, from the
	// finest; those past the farthest of it draw nothing.
	_, rows := shadow_stats(t, r)
	levels := int(r.main.targets.shadow_atlas.levels)
	floors, with_slab := 0, 0
	for row, k in rows[:levels] {
		instances := row.instances[.Static]
		testing.expectf(t, instances <= 2 && shadow_casters(row) == instances, "level %d draws %v instances of the floor and the slab", k, row.instances)
		if instances >= 1 {
			testing.expectf(t, floors == k, "level %d draws the floor after %d levels that do", k, floors)
			floors = k + 1
		}
		if instances == 2 {with_slab += 1}
	}
	testing.expectf(t, levels >= 7 && floors >= 1 && floors < levels, "the receivers read %d of %d levels", floors, levels)
	testing.expectf(t, with_slab >= 1 && with_slab <= 3, "%d of %d levels draw the slab", with_slab, levels)
	expect_clean(t, f.device)
}

// The maps of the sun draw only the casters whose footprint covers a square
// a receiver of the view reads this frame, by its depth, and nothing from
// the frames before: a caster behind a wall, over ground the view does not
// see, is drawn into no level and changes nothing of the image, and wherever
// the view looks and however it turns, the ground in the shadows of the
// casters near it, on the border of a level too, is in shadow.
@(test)
render_the_sun_maps_draw_the_casters_of_what_the_view_sees :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	box :: proc(f: ^Cube_Fixture, id: u64, at, size: Vec3) -> Instance_Desc {return {object_id = id, mesh = f.cube, transform = trs(at, size), tint = {0.6, 0.6, 0.6}}}
	instances := []Instance_Desc{
		box(&f, 1, {0, -0.1, 0}, {400, 0.2, 400}),
		box(&f, 2, {0, 0, -10}, {40, 10, 1}),    // a wall 10 m before the eye, 5 m high
		box(&f, 4, {3, 1, 4}, {1, 2, 1}),        // near the eye, behind it
		box(&f, 5, {-7.5, 1, 6}, {0.5, 2, 0.5}), // on the border of the second level
		box(&f, 6, {60, 4, 60}, {4, 8, 4}),      // far away
		box(&f, 3, {0, 3, -25}, {2, 0.4, 2}),    // behind the wall, over ground it hides
	}
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	eye := Vec3{0, 2, 0}
	view :: proc(eye, forward: Vec3) -> Camera {
		return {position = eye, forward = forward, up = {0, 1, 0} if abs(linalg.normalize(forward).y) < 0.95 else {0, 0, -1}, fov_y = 60, near = 0.05, far = 500, exposure = UNIT_EXPOSURE}
	}
	drawn :: proc(t: ^testing.T, r: ^Renderer, camera: Camera) -> (pixels: []u8, casters: [SHADOW_SUN_LEVELS]u32) {
		for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		pixels = shadow_frame_read(t, r)
		_, rows := shadow_stats(t, r)
		for row, k in rows[:r.main.targets.shadow_atlas.levels] {casters[k] = shadow_casters(row)}
		return
	}
	// At the wall, with and without the caster behind it.
	wall := view(eye, {0, 0, -1})
	testing.expect(t, scene_given(r, instances[:5], nil, sun, {sky = {0, 0, 0}}))
	without, without_casters := drawn(t, r, wall)
	defer delete(without)
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0, 0, 0}}))
	hidden, hidden_casters := drawn(t, r, wall)
	defer delete(hidden)
	differ, alike := shadow_frames_alike(hidden, without)
	testing.expectf(t, alike && hidden_casters == without_casters, "the caster behind the wall: %d values differ, levels draw %v casters, %v without it", differ, hidden_casters, without_casters)
	// The ground in the shadows of the casters near the eye, and beside them.
	Pair :: struct {name: string, shaded, lit: Vec3}
	pairs := []Pair{
		{"near the eye", {2.2, 0.001, 3.3}, {2.2, 0.001, 5}},
		{"on the border of the second level", {-7.95, 0.001, 5.7}, {-8, 0.001, 4.3}},
	}
	seen: [2]int
	forwards: [dynamic]Vec3
	defer delete(forwards)
	// A view that turns, a step at a time.
	for step in 0 ..< 8 {
		angle := f32(step) * math.PI / 4
		append(&forwards, Vec3{math.sin(angle), -0.1, -math.cos(angle)})
	}
	append(&forwards, Vec3{0.2, -1, 0.1}, -sun.direction, Vec3{0.1, 1, -0.3})
	for forward in forwards {
		camera := view(eye, forward)
		pixels, _ := drawn(t, r, camera)
		defer delete(pixels)
		for pair, i in pairs {
			on := linalg.dot(pair.shaded - eye, linalg.normalize(forward)) > 0.5 && linalg.dot(pair.lit - eye, linalg.normalize(forward)) > 0.5
			if !on {continue}
			a, b := project(r, camera, pair.shaded), project(r, camera, pair.lit)
			if a.x < 2 || a.y < 2 || b.x < 2 || b.y < 2 || a.x > 189 || a.y > 125 || b.x > 189 || b.y > 125 {continue}
			seen[i] += 1
			shaded, lit := pixel(pixels, 192, a)[0], pixel(pixels, 192, b)[0]
			testing.expectf(t, lit > 40 && shaded < 0.6 * lit, "looking along %v, the ground %s: %f in its shadow against %f beside it", forward, pair.name, shaded, lit)
		}
	}
	testing.expectf(t, seen[0] >= 1 && seen[1] >= 1, "the views saw the shadows %v times", seen)
	expect_clean(t, f.device)
}

// A list of the cull of the maps without room for a view leaves casters out
// of the frame that finds it short, counted, and grows: the frames after give
// what lists with room give.
@(test)
render_a_list_of_the_maps_without_room_grows_and_gives_what_one_with_room_gives :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances: [65]Instance_Desc
	instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {160, 0.2, 160}), tint = {0.8, 0.8, 0.8}}
	for k in 1 ..< len(instances) {
		instances[k] = {object_id = u64(k + 1), mesh = f.cube, transform = trs({f32((k - 1) % 8) * 0.9 + 0.8, 0.8, f32((k - 1) / 8) * 0.9 + 0.8}, {0.2, 1.6, 0.2}), tint = {0.5, 0.5, 0.5}}
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true}
	testing.expect(t, scene_given(r, instances[:], nil, sun, {sky = {0, 0, 0}}))
	camera := Camera{position = {4, 5, 11}, forward = {0, -5, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 8 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	whole := shadow_frame_read(t, r)
	defer delete(whole)
	for list in ([]Cull_List{.Shadow_Chunks, .Shadow_Entries}) {
		rhi.device_wait_idle(f.device)
		r.scene.cull_capacity[list], r.scene.cull_wanted[list] = 2, 2
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		short, _ := shadow_stats(t, r)
		for _ in 0 ..< 8 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		grown := shadow_frame_read(t, r)
		defer delete(grown)
		differ, alike := shadow_frames_alike(grown, whole)
		testing.expectf(t, alike && r.scene.cull_capacity[list] > 2, "%v with room for 2 (%d clusters drawn that frame): %d of %d values differ once it grew to %d", list, short.clusters, differ, len(grown), r.scene.cull_capacity[list])
	}
	expect_clean(t, f.device)
}

// A frame asked for counts what each mesh and each material of the view cost
// it: the instances, clusters and triangles the view drew, the pixels each
// owns and what the maps of the sun drew of it; a mesh out of the view or
// behind a wall costs the view nothing, also when the frame after the request
// is a cut that culls without the pyramid of its frame before, and the frames
// after the one counted count nothing again.
@(test)
render_a_frame_asked_for_counts_its_cost_by_mesh_and_material :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled, settings.taa = false, false
	width, height :: 128, 96
	if !cube_fixture_init(t, &f, width, height, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	testing.expect(t, materials_set(r, {red}), r.error)
	red_vertices, red_indices := cube_mesh(material = 1)
	red_cube, red_added := mesh_add(r, red_vertices[:], red_indices[:])
	vertices, indices := cube_mesh()
	apart, apart_added := mesh_add(r, vertices[:], indices[:])
	hidden, hidden_added := mesh_add(r, vertices[:], indices[:])
	if !testing.expect(t, red_added && apart_added && hidden_added, r.error) {return}
	_, refused := renderer_cost(r)
	testing.expect(t, !refused, "a count nobody asked for")
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = 1},
		{object_id = 2, mesh = red_cube, transform = trs({-1.5, 0.5, 0}, 1), tint = 1},
		{object_id = 3, mesh = red_cube, transform = trs({0, 0.5, 0}, 1), tint = 1},
		{object_id = 4, mesh = red_cube, transform = trs({1.5, 0.5, 0}, 1), tint = 1},
		{object_id = 5, mesh = apart, transform = trs({0, 0.5, 60}, 1), tint = 1},
		{object_id = 6, mesh = f.cube, transform = trs({-3.45, 1, -2.5}, {4, 4, 0.2}), tint = 1},
		{object_id = 7, mesh = hidden, transform = trs({-4, 0.5, -4}, 1), tint = 1},
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true}
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0.3, 0.4, 0.6}}))
	camera := Camera{position = {0, 4, 7}, forward = {0, -4, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	if !testing.expect_value(t, renderer_cost_ask(r), "") {return}
	testing.expect(t, renderer_frame(r, {camera = camera, camera_cut = true}), r.error)
	cost: Cost
	ready := false
	for _ in 0 ..< 8 {
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		if cost, ready = renderer_cost(r); ready {break}
	}
	if !testing.expect(t, ready, "the count of the frame asked for never came") {return}
	testing.expect(t, len(cost.meshes) == len(r.scene.meshes) && len(cost.materials) == len(r.scene.materials))
	floor, cubes, away, behind := cost.meshes[f.cube], cost.meshes[red_cube], cost.meshes[apart], cost.meshes[hidden]
	testing.expect_value(t, floor.instances, 2)
	testing.expect_value(t, cubes.instances, 3)
	testing.expect_value(t, away, Cost_Row{})
	testing.expectf(t, behind.instances == 0 && behind.clusters == 0 && behind.pixels == 0, "the view drew the cube behind the wall: %v", behind)
	for row, name in ([2]Cost_Row{floor, cubes}) {
		testing.expectf(t, row.clusters > 0 && row.raster_triangles > 0 && row.triangles >= row.raster_triangles && row.pixels > 0, "mesh %d: %v", name, row)
	}
	testing.expectf(t, cubes.shadow_clusters > 0 && cubes.shadow_triangles > 0, "the maps drew nothing of the cubes: %v", cubes)
	// The red cubes alone are of the red material, which counts no instances.
	shown := cost.materials[1]
	testing.expect_value(t, shown, Cost_Row{clusters = cubes.clusters, triangles = cubes.triangles, raster_triangles = cubes.raster_triangles, pixels = cubes.pixels, shadow_clusters = cubes.shadow_clusters, shadow_triangles = cubes.shadow_triangles})
	// Every pixel of the target is of one mesh and one material, or of the sky.
	mesh_pixels, material_pixels: u32
	for row in cost.meshes {mesh_pixels += row.pixels}
	for row in cost.materials {material_pixels += row.pixels}
	testing.expectf(t, mesh_pixels == material_pixels && mesh_pixels <= width * height, "pixels of the meshes %d, of the materials %d", mesh_pixels, material_pixels)
	counted := cost.frame
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	again, still := renderer_cost(r)
	testing.expect(t, still && again.frame == counted, "a frame nobody asked about counted")
}

// A sun low over open ground: a line on the ground away from the eye crosses
// several levels of the sun, which meet where the texel of one is twice that
// of the next, and shows no line where they meet, lit beside the long shadow
// of a pole and dark in it.
@(test)
render_a_low_sun_shows_no_line_between_levels :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 256, 192, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, -40}, {120, 0.2, 120}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({-1.5, 1, -2}, {0.6, 2, 0.6}), tint = {0.5, 0.5, 0.5}},
	}
	// Behind the eye, 14 degrees up: the shadow of the pole runs 8 m away from it.
	sun := Sun_Desc{direction = linalg.normalize(Vec3{0, 0.25, 1}), color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true}
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0, 0, 0}}))
	camera := Camera{position = {0, 1.6, 2}, forward = {0, -0.12, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 200, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	if !testing.expect(t, ok, r.error) {return}
	defer delete(pixels)
	lit: [40]f32
	for &v, k in lit {v = pixel(pixels, w, project(r, camera, {1.2, 0.001, -0.5 - 0.75 * f32(k)}))[0]}
	sorted := lit
	slice.sort(sorted[:])
	middle := sorted[len(sorted) / 2]
	testing.expectf(t, middle > 30, "the ground is lit: %f", middle)
	for v, k in lit {testing.expectf(t, abs(v - middle) <= 0.12 * middle, "the ground %f m away has %f against %f along the line", 0.5 + 0.75 * f32(k), v, middle)}
	for k in 0 ..< 7 {
		shaded := pixel(pixels, w, project(r, camera, {-1.5, 0.001, -3.5 - 0.7 * f32(k)}))[0]
		testing.expectf(t, shaded < 0.5 * middle, "the shadow of the pole %f m away has %f against %f", 3.5 + 0.7 * f32(k), shaded, middle)
	}
	expect_clean(t, f.device)
}

// A jump of the origin moves no shadow: the texels of the levels of the sun
// lie on the world and the local rays move with the scene.
@(test)
render_an_origin_jump_gives_what_whole_maps_give :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances: [7]Instance_Desc
	instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {8000, 0.2, 8000}), tint = {0.8, 0.8, 0.8}}
	for k in 1 ..< len(instances) {
		instances[k] = {object_id = u64(k + 1), mesh = f.cube, transform = trs({f32(k % 3) * 300 - 300, 150, -500 - f32(k / 3) * 500}, {40, 300, 40}), tint = {0.5, 0.5, 0.5}}
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true}
	lamp := Light_Desc{position = {0, 45, 150}, color = {1, 1, 1}, intensity = 4000 * math.PI, range = 120, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances[:], []Light_Desc{lamp}, sun, {sky = {0, 0, 0}}))
	camera := Camera{position = {0, 40, 200}, forward = {0, -0.08, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 5000, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	before := shadow_frame_read(t, r)
	defer delete(before)
	renderer_origin_set(r, {ORIGIN_STEP, 0, 0})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	jumped := shadow_frame_read(t, r)
	defer delete(jumped)
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	settled := shadow_frame_read(t, r)
	defer delete(settled)
	for pair in ([][2][]u8{{jumped, settled}, {jumped, before}}) {
		differ, alike := shadow_frames_alike(pair[0], pair[1])
		testing.expectf(t, alike, "%d of %d values of the frame of the jump differ", differ, len(jumped))
	}
	expect_clean(t, f.device)
}

@(test)
render_diffuse_color_bleeding :: proc(t: ^testing.T) {
	f: Cube_Fixture
	// The indirect light itself: the lit floor of a room this bright goes white
	// through the display transform.
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// A closed white room whose ceiling is a red emitter: the floor only
	// receives red light, by indirect diffuse transport.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {6, 0.2, 6}), tint = {0.9, 0.9, 0.9}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 3.1, 0}, {6, 0.2, 6}), tint = {1, 0, 0}, emission = {3, 0, 0}},
		{object_id = 3, mesh = f.cube, transform = trs({-3.1, 1.5, 0}, {0.2, 3.4, 6}), tint = {0.9, 0.9, 0.9}},
		{object_id = 4, mesh = f.cube, transform = trs({3.1, 1.5, 0}, {0.2, 3.4, 6}), tint = {0.9, 0.9, 0.9}},
		{object_id = 5, mesh = f.cube, transform = trs({0, 1.5, -3.1}, {6, 3.4, 0.2}), tint = {0.9, 0.9, 0.9}},
		{object_id = 6, mesh = f.cube, transform = trs({0, 1.5, 3.1}, {6, 3.4, 0.2}), tint = {0.9, 0.9, 0.9}},
	}
	scene_given(r, instances, nil, {}, {sky = {0, 0, 0}})
	camera := Camera{position = {0, 2.5, 2.5}, forward = {0, -2.5, -2.5}, up = {0, 1, 0}, fov_y = 70, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 16 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	floor := pixel(pixels, w, project(r, camera, {0, 0.001, 0}))
	testing.expectf(t, floor[0] > 40 && floor[0] > floor[1] * 2 && floor[0] > floor[2] * 2, "floor lit only by red bounce light, got %v", floor)
	expect_clean(t, f.device)
}

@(test)
render_probes_keep_rough_metal_lighting_when_a_wall_moves :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.probe_budget=8
    settings.taa=false
    if !cube_fixture_init(t,&f,128,96,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    metal:=DEFAULT_MATERIAL
    metal.metallic,metal.roughness=1,0.9
    materials_set(r,{metal})
    instances:=[]Instance_Desc{
        {object_id=1,mesh=f.cube,transform=trs({0,-0.1,0},{14,0.2,14}),tint={1,1,1}},
        {object_id=2,mesh=f.cube,transform=trs({0,0.75,0},{1.5,1.5,1.5}),material=1,tint={1,1,1}},
        {object_id=3,mesh=f.cube,transform=trs({-6,1.5,0},{0.2,3,14}),tint={1,1,1}},
    }
    scene_given(r,instances,nil,{}, {sky={0.5,0.5,0.5}})
    camera:=Camera{position={4,5,8},forward={-4,-4.25,-8},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    for _ in 0..<128 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
    before,width,_,ok:=golden_capture(r)
    testing.expect(t,ok)
    if !ok {return}
    defer delete(before)
    point:=project(r,camera,{0,1.5,0})
    reference:=pixel(before,width,point)
    testing.expect(t,reference.r>60)
    for x in ([3]f32{-9,-12,-6}) {
        testing.expect(t,scene_move(r,{2},{trs({x,1.5,0},{0.2,3,14})}))
        testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
        after,w,_,captured:=golden_capture(r)
        testing.expect(t,captured)
        if !captured {continue}
        actual:=pixel(after,w,point)
        testing.expectf(t,actual.r>=reference.r*0.65,"moving wall to %v: metal %v, before %v",x,actual,reference)
        delete(after)
    }
    expect_clean(t,f.device)
}

// What the probes trace and light in the frames after the one given, at most
// in one of them: the counts come back two frames late.
@(private = "file")
probe_work_after :: proc(t: ^testing.T, r: ^Renderer, camera: Camera, frames := 4) -> (probes, traced, lit: u32) {
	for _ in 0 ..< frames {
		testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)
		rhi.device_wait_idle(r.device)
		probes, traced, lit = max(probes, r.stats.probes_traced), max(traced, r.stats.probe_rays_traced), max(lit, r.stats.probe_hits_lit)
	}
	return
}

// No probe is traced while nothing changes, but by turns those whose rays
// meet a program that reads the time.
@(test)
render_probes_trace_and_light_only_what_a_change_crosses :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// A floor and a wall, a lamp at one end of them and a box that glows green
	// away from both; none of their faces on a plane of the probes.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.5, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1.1, -3.5}, {14, 3, 0.2}), tint = {0.8, 0.8, 0.8}, material = 1},
		{object_id = 3, mesh = f.cube, transform = trs({5.65, 0.35, 4}, {1.5, 1.5, 1.5}), tint = {1, 1, 1}, emission = {0, 4, 0}},
	}
	lamp := Light_Desc{position = {-5, 1.1, -1.5}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 3, indirect = 1, scattering = 1}
	testing.expect(t, materials_set(r, {DEFAULT_MATERIAL}))
	scene_given(r, instances, {lamp}, {}, {sky = {0.02, 0.02, 0.02}})
	camera := Camera{position = {2.6, 2.2, 3}, forward = {0.4, -1.6, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 96 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
	rhi.device_wait_idle(f.device)
	probes, traced, lit := probe_work_after(t, r, camera)
	testing.expectf(t, probes == 0 && traced == 0 && lit == 0, "with nothing changed no probe is traced: %d probes, %d rays, %d hits", probes, traced, lit)
	rays := r.ddgi.total * r.ddgi.rays_per_probe
	settle :: proc(t: ^testing.T, r: ^Renderer, camera: Camera) {
		for _ in 0 ..< 96 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
		_, traced, lit := probe_work_after(t, r, camera)
		testing.expectf(t, traced == 0 && lit == 0, "settled again: %d rays, %d hits", traced, lit)
	}

	// A texture no material names comes and goes, as the image of a capture: nothing a ray meets changes.
	testing.expect(t, !textures_feedback_pending(r))
	image, made := view_texture_add(r, 16, 16, "capture")
	testing.expect(t, made, r.error)
	testing.expect(t, view_texture_remove(r, image))
	testing.expect(t, !textures_feedback_pending(r), "the capture target needs no texture feedback")
	probes, traced, lit = probe_work_after(t, r, camera)
	testing.expectf(t, probes == 0 && traced == 0 && lit == 0, "a texture no material names traces nothing when it goes: %d probes, %d rays, %d hits", probes, traced, lit)

	// One the wall shows is loaded again under its handle: the rays that meet the wall are traced again.
	white := [4]u8{255, 255, 255, 255}
	paint, painted := texture_add(r, {pixels = white[:], width = 1, height = 1, srgb = true, name = "paint"})
	testing.expect(t, painted, r.error)
	textured := DEFAULT_MATERIAL
	textured.textures[.Base_Color] = paint
	testing.expect(t, materials_set(r, {textured}))
	settle(t, r, camera)
	testing.expect(t, texture_remove(r, paint))
	again, loaded := texture_add(r, {pixels = white[:], width = 1, height = 1, srgb = true, name = "paint"})
	testing.expect(t, loaded && again == paint, r.error)
	probes, traced, lit = probe_work_after(t, r, camera)
	testing.expectf(t, traced > 0, "a texture a material names traces the rays that meet it when it goes: %d rays", traced)
	settle(t, r, camera)

	// The lamp changes color before anything else changes, which the probes it
	// wakes would check their rays against: the hits it reaches take their
	// light again, and no ray is traced.
	lamp.color = {1, 0.9, 0.8}
	testing.expect(t, scene_light_update(r, 0, lamp))
	probes, traced, lit = probe_work_after(t, r, camera)
	testing.expectf(t, lit > 0 && lit < rays / 2 && traced == 0, "a light that changes lights again the hits it reaches and traces nothing: %d hits, %d rays of %d", lit, traced, rays)
	settle(t, r, camera)

	before, width, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(before)
	beside := project(r, camera, {4.2, -0.39, -2})
	was := pixel(before, width, beside)

	// The box comes before the wall: the second frame after shows its glow on
	// the floor beside it, as the contact pass reads the probes the frame
	// before updated (pass_contact).
	testing.expect(t, scene_move(r, {2}, {trs({2.65, 0.35, -2}, {1.5, 1.5, 1.5})}))
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
	rhi.device_wait_idle(f.device)
	after, _, _, captured := golden_capture(r)
	testing.expect(t, captured, r.error)
	if captured {
		now := pixel(after, width, beside)
		testing.expectf(t, now[1] > was[1] + 20 && now[1] > now[0] * 1.5, "the floor takes the glow of the box in the frame after it comes: %v, before %v", now, was)
		delete(after)
	}
	settle(t, r, camera)

	// It moves half a metre: only the rays that cross where it was and where it is are traced again.
	testing.expect(t, scene_move(r, {2}, {trs({3.15, 0.35, -2}, {1.5, 1.5, 1.5})}))
	probes, traced, lit = probe_work_after(t, r, camera)
	testing.expectf(t, traced > 0 && traced < rays / 4, "a box that moves traces again the rays that cross it: %d of %d", traced, rays)
	settle(t, r, camera)

	// The wall takes a program that reads the time (Grid, as if it did): once
	// the change settles, the probes whose rays meet it trace them by turns.
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	grid.reads += {.Time}
	timed := DEFAULT_MATERIAL
	timed.program_id = grid.id
	timed.custom_params = program_defaults(grid)
	testing.expect(t, materials_set(r, {timed}))
	for _ in 0 ..< 96 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
	probes, traced, lit = probe_work_after(t, r, camera)
	testing.expectf(t, probes > 0 && traced > 0 && traced < rays / 4, "the rays that meet a program that reads the time are traced by turns: %d probes, %d rays of %d", probes, traced, rays)
	expect_clean(t, f.device)
}

// The probes of the volume as the GPU holds them after the frames given.
@(private = "file")
probes_read :: proc(t: ^testing.T, r: ^Renderer, allocator := context.temp_allocator) -> []Gpu_Probe {
	rhi.device_wait_idle(r.device)
	probes := make([]Gpu_Probe, r.ddgi.total, allocator)
	testing.expect(t, rhi.buffer_read_slice(r.device, r.ddgi.probes, 0, probes))
	return probes
}

// The cell of the world slot `index` of the volume stands for this frame (probe_slot_cell).
@(private = "file")
probe_slot_cell_of :: proc(g: ^Ddgi_State, index: u32) -> [3]i32 {
	counts := [3]i32{i32(g.counts[0]), i32(g.counts[1]), i32(g.counts[2])}
	size := u32(counts.x * counts.y * counts.z)
	cascade, local := index / size, i32(index % size)
	wrapped := [3]i32{local % counts.x, (local / counts.x) % counts.y, local / (counts.x * counts.y)}
	corner := g.cells[cascade].xyz
	from := ((corner % counts) + counts) % counts
	return corner + ((wrapped - from) % counts + counts) % counts
}

// A wall whose program reads the time: once a turn leaves the light of a
// probe where it was, the probe waits twice as long for the next, up to
// 1 << PROBE_WAIT_MOST frames, so that a light the time does not move costs
// about nothing, while one it moves is gathered every turn, and one that
// starts moving is gathered within that bound.
@(test)
render_probes_follow_time_by_what_it_changes :: proc(t: ^testing.T) {
	Case :: struct {name: string, glow: [3]f64, rate, start: f64, follows: bool}
	cases := []Case{
		{"a glow of nothing", {0, 0, 0}, 1, 0, false},
		{"a faint glow that pans", {0, 0.00005, 0}, 1, 0, false},
		{"a glow that waves", {0, 4, 0}, 6, 0, true},
		{"a glow that comes on later", {0, 4, 0}, 0, 20, true},
	}
	WAIT :: 1 << abi.PROBE_WAIT_MOST
	for c in cases {
		f: Cube_Fixture
		settings := test_settings()
		settings.taa = false
		if !cube_fixture_init(t, &f, 96, 64, settings, programs = true) {return}
		defer fixture_destroy(&f)
		defer expect_clean(t, f.device)
		r := f.renderer
		pulse := program_find(r, "Pulse", .Surface)
		if !testing.expect(t, pulse != nil, "the tests have the Pulse program") {return}
		glowing := DEFAULT_MATERIAL
		glowing.program_id = pulse.id
		glowing.custom_params = program_defaults(pulse)
		program_parameter_set(&glowing.custom_params, program_parameter(pulse, "glow"), {c.glow.x, c.glow.y, c.glow.z, 0})
		program_parameter_set(&glowing.custom_params, program_parameter(pulse, "rate"), {c.rate, 0, 0, 0})
		program_parameter_set(&glowing.custom_params, program_parameter(pulse, "start"), {c.start, 0, 0, 0})
		testing.expect(t, materials_set(r, {glowing}))
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.5, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}},
			{object_id = 2, mesh = f.cube, transform = trs({0, 1.1, -3.5}, {14, 3, 0.2}), tint = {0.8, 0.8, 0.8}, material = 1},
		}
		sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1, enabled = true, indirect = 1, scattering = 1}
		scene_given(r, instances, nil, sun, {sky = {0.05, 0.05, 0.05}})
		camera := Camera{position = {2.6, 2.2, 3}, forward = {0.4, -1.6, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		frame := 0
		step :: proc(t: ^testing.T, r: ^Renderer, camera: Camera, frame: ^int) {
			testing.expect(t, renderer_frame(r, {camera = camera, time = f32(frame^) / 60, inspection = {mode = .Indirect}}), r.error)
			frame^ += 1
		}
		// The change of the material wakes the probes for a while; then their turns go by.
		for frame < 900 {step(t, r, camera, &frame)}
		passing := 0
		for p in probes_read(t, r) {if p.cell.w & 0x80 != 0 {passing += 1}}
		if c.start == 0 {
			traced := 0
			for _ in 0 ..< WAIT {
				step(t, r, camera, &frame)
				rhi.device_wait_idle(r.device)
				traced += int(r.stats.probes_traced)
			}
			if c.follows {
				turn := min(passing, int(max(r.ddgi.budget / 8, 1)))
				testing.expectf(t, traced >= turn * WAIT / 2, "%s: its probes are gathered every turn, %d a frame: %d over %d frames, %d probes", c.name, turn, traced, WAIT, passing)
			} else {
				testing.expectf(t, traced <= passing * 2, "%s: its probes are gathered about once in %d frames: %d, %d probes", c.name, WAIT, traced, passing)
				// Gathered that seldom, the still view stays as steady as when it
				// was gathered every turn: no step shows.
				testing.expect(t, renderer_frame(r, {camera = camera, time = f32(frame) / 60}), r.error)
				frame += 1
				rhi.device_wait_idle(r.device)
				first, _, _, ok := golden_capture(r)
				if !testing.expect(t, ok, r.error) {continue}
				defer delete(first)
				most := 0
				for _ in 0 ..< 60 {
					testing.expect(t, renderer_frame(r, {camera = camera, time = f32(frame) / 60}), r.error)
					frame += 1
					rhi.device_wait_idle(r.device)
					now, _, _, captured := golden_capture(r)
					if !captured {break}
					for v, i in now {most = max(most, abs(int(v) - int(first[i])))}
					delete(now)
				}
				testing.expectf(t, most <= 1, "%s: the lit view moves by %d over 60 frames", c.name, most)
			}
			continue
		}
		// Off until the time comes, then the floor beside the wall takes its glow within the bound.
		before, width, _, ok := golden_capture(r)
		if !testing.expect(t, ok, r.error) {continue}
		defer delete(before)
		floor := project(r, camera, {1, -0.39, -2.4})
		was := pixel(before, width, floor)
		testing.expectf(t, f64(frame) < c.start * 60, "%s: the glow is still off", c.name)
		for f64(frame) < c.start * 60 {step(t, r, camera, &frame)}
		lit := -1
		for k in 0 ..< WAIT + 8 {
			step(t, r, camera, &frame)
			rhi.device_wait_idle(r.device)
			after, _, _, captured := golden_capture(r)
			if !captured {break}
			now := pixel(after, width, floor)
			delete(after)
			if now[1] > was[1] + 20 {lit = k; break}
		}
		testing.expectf(t, lit >= 0, "%s: the floor takes the glow within %d frames of it coming on (it was %v)", c.name, WAIT + 8, was)
	}
}

// Probes whose rays meet a program that reads the time, and that wait longer
// for their turns while it changes nothing, settle to the light the same
// scene gives without the time: a turn that thins out leaves no probe short.
@(test)
render_probes_settle_to_the_same_light_with_the_time :: proc(t: ^testing.T) {
	settled: [2][]u8
	defer for image in settled {delete(image)}
	for timed, k in ([2]bool{false, true}) {
		f: Cube_Fixture
		settings := test_settings()
		settings.taa = false
		settings.probe_budget = 64
		if !cube_fixture_init(t, &f, 96, 64, settings, programs = true) {return}
		defer fixture_destroy(&f)
		defer expect_clean(t, f.device)
		r := f.renderer
		material := DEFAULT_MATERIAL
		if timed {
			pulse := program_find(r, "Pulse", .Surface)
			if !testing.expect(t, pulse != nil, "the tests have the Pulse program") {return}
			material.program_id, material.custom_params = pulse.id, program_defaults(pulse)
		}
		testing.expect(t, materials_set(r, {material}))
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.5, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}, material = 1},
			{object_id = 2, mesh = f.cube, transform = trs({0, 1.1, -3.5}, {14, 3, 0.2}), tint = {0.8, 0.6, 0.4}, material = 1},
			{object_id = 3, mesh = f.cube, transform = trs({-3, 0.5, -1}, {1, 2, 1}), tint = {0.4, 0.8, 0.4}},
		}
		sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1, enabled = true, indirect = 1, scattering = 1}
		scene_given(r, instances, nil, sun, {sky = {0.05, 0.05, 0.05}})
		camera := Camera{position = {2.6, 2.2, 3}, forward = {0.4, -1.6, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for frame in 0 ..< 1500 {testing.expect(t, renderer_frame(r, {camera = camera, time = f32(frame) / 60, inspection = {mode = .Indirect}}), r.error)}
		rhi.device_wait_idle(r.device)
		image, _, _, ok := golden_capture(r)
		if !testing.expect(t, ok, r.error) {return}
		settled[k] = image
	}
	if len(settled[0]) != len(settled[1]) || len(settled[0]) == 0 {return}
	sums: [2]f64
	most := 0
	for v, i in settled[0] {
		if i % 4 == 3 {continue}
		sums[0] += f64(v)
		sums[1] += f64(settled[1][i])
		most = max(most, abs(int(v) - int(settled[1][i])))
	}
	testing.expectf(t, abs(sums[1] / sums[0] - 1) < 0.005 && most <= 4, "the indirect light with the time is %.2f%% of that without, a pixel %d apart", sums[1] / sums[0] * 100, most)
}

// A batch that sways in a wind (Batch_Desc.sway, batches_wind) is met by the
// rays of the probe volume at rest whatever the wind: in a canopy around the
// probes, a wind that blows or gusts gives them the light and the turns of
// the same scene without it, as far as two runs of one scene agree.
@(test)
render_probes_see_swaying_batches_at_rest :: proc(t: ^testing.T) {
	Case :: struct {name: string, share: f32, gusts: bool}
	cases := [3]Case{{"calm", 0, false}, {"blowing", 1, false}, {"gusting", 0.5, true}}
	light: [3]f64
	traced: [3]int
	for c, k in cases {
		f: Cube_Fixture
		settings := test_settings()
		settings.taa = false
		settings.probe_budget = 64
		if !cube_fixture_init(t, &f, 96, 64, settings, programs = true) {return}
		defer fixture_destroy(&f)
		defer expect_clean(t, f.device)
		r := f.renderer
		pulse := program_find(r, "Pulse", .Surface)
		if !testing.expect(t, pulse != nil, "the tests have the Pulse program") {return}
		timed := DEFAULT_MATERIAL
		timed.program_id, timed.custom_params = pulse.id, program_defaults(pulse)
		testing.expect(t, materials_set(r, {timed}))
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {200, 0.2, 200}), tint = {0.8, 0.8, 0.8}, material = 1},
			{object_id = 2, mesh = f.cube, transform = trs({0, 1.5, -6}, {200, 3, 0.2}), tint = {0.7, 0.6, 0.5}},
		}
		sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
		scene_given(r, instances, nil, sun, {sky = {0.2, 0.3, 0.5}})
		// Layers of leaves half a metre apart around the probes, swaying up to a metre,
		// whose program reads the time: the rays that meet them are traced at
		// every turn of their probes.
		leaves := make([dynamic]Batch_Instance, context.temp_allocator)
		for x in 0 ..< 4 {for y in 0 ..< 6 {for z in 0 ..< 3 {append(&leaves, batch_instance({f32(x) * 2.5 - 4 + f32(y % 2), 0.4 + f32(y) * 0.5, f32(z) * 2.5 - 5}, 1, {2, 0.08, 2}))}}}
		batch, problem := batch_set(r, 0, 0, {mesh = f.cube, material = 1, tint = 0.4, flags = {.Casts_Shadow, .Ray_Visible}, sway = 0.5}, leaves[:])
		if !testing.expectf(t, problem == "", "%s", problem) {return}
		defer batch_remove(r, batch)
		camera := Camera{position = {0, 2, 4}, forward = {0, -1, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 200, exposure = UNIT_EXPOSURE}
		for frame in 0 ..< 1200 {
			testing.expect(t, batches_wind(r, 0, c.share + (0.4 * math.sin(f32(frame) * 0.1) if c.gusts else 0)))
			testing.expect(t, renderer_frame(r, {camera = camera, time = f32(frame) / 60, inspection = {mode = .Indirect}}), r.error)
			if frame < 944 {continue}
			rhi.device_wait_idle(r.device)
			traced[k] += int(r.stats.probes_traced)
		}
		// The light the probes hold, decoded from the atlas (probe_light_decode).
		desc := rhi.texture_desc(r.device, r.ddgi.irradiance)
		atlas := make([]f16, int(desc.width * desc.height) * 4)
		defer delete(atlas)
		testing.expect(t, rhi.texture_read(r.device, r.ddgi.irradiance, slice.to_bytes(atlas)))
		for v, i in atlas {if i % 4 != 3 {light[k] += math.pow(f64(v), 5)}}
	}
	for k in 1 ..< len(cases) {
		testing.expectf(t, abs(light[k] / light[0] - 1) < 0.002 && abs(traced[k] - traced[0]) <= traced[0] / 8, "%s: the probes see the leaves as without wind: their light %.3f%% of it, %d probes traced over 256 frames against %d", cases[k].name, light[k] / light[0] * 100, traced[k], traced[0])
	}
}

// A tree of a mesh that leads back to itself (stale or broken while a frame
// reads it) does not keep a ray of the software tracer walking until the
// device resets: the walk stops at TRACE_STEPS_MAX (trace.slang), the frame
// ends and the probe volume counts the rays it cut short. A sound tree cuts none.
@(test)
render_a_circular_tree_cuts_the_walk_of_a_ray_short :: proc(t: ^testing.T) {
	settings := test_settings()
	settings.trace_mode = .Software
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{{object_id = 1, mesh = f.cube, transform = trs({0, 1, 0}, {2, 2, 2}), tint = {0.8, 0.8, 0.8}}}
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, instances, nil, sun, {sky = {0.2, 0.3, 0.5}})
	camera := Camera{position = {0, 2, 6}, forward = {0, -0.2, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 200, exposure = UNIT_EXPOSURE}
	cut_short :: proc(t: ^testing.T, r: ^Renderer) -> (traced, cut: u32) {
		counts: [3]u32
		rhi.device_wait_idle(r.device)
		testing.expect(t, rhi.buffer_read_slice(r.device, r.ddgi.chosen, ddgi_counts_offset(&r.ddgi), counts[:]))
		return counts[0], counts[2]
	}
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	traced, cut := cut_short(t, r)
	testing.expectf(t, traced > 0 && cut == 0, "a sound tree cuts no ray short: %d of %d", cut, traced)
	// The root of the tree of the cube becomes a node whose first child is itself.
	root := r.scene.meshes[f.cube].rays[0].bvh_root
	node: [1]Gpu_Bvh_Node
	if !testing.expect(t, rhi.buffer_read_slice(r.device, r.scene.blas_node_buffer, u64(root) * size_of(Gpu_Bvh_Node), node[:])) {return}
	testing.expect(t, node[0].count == 0, "the root of the cube has children")
	node[0].left_first = 0
	testing.expect(t, rhi.buffer_upload(r.device, r.scene.blas_node_buffer, u64(root) * size_of(Gpu_Bvh_Node), slice_bytes(node[:])))
	// Another volume: every probe traces its rays again.
	changed := r.settings
	changed.probe_spacing = 1.25
	testing.expect(t, renderer_apply_settings(r, changed))
	start := time.now()
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	traced, cut = cut_short(t, r)
	testing.expectf(t, cut > 0 && cut <= traced, "the walks of the rays that reach the cube stop: %d of %d", cut, traced)
	testing.expectf(t, time.since(start) < 2 * time.Second, "the frame ends: %v", time.since(start))
	expect_clean(t, f.device)
}

// A camera cut restarts view sampling. Absolute probe ages still advance across worlds.
@(test)
a_fresh_view_gathers_the_same_probes_after_other_views :: proc(t: ^testing.T) {
	BUDGET :: 37
	settings := test_settings()
	settings.probe_grid, settings.probe_budget = 16, BUDGET
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {60, 0.2, 60}), tint = 1}
	camera := Camera{position = {0, 2, 4}, forward = {0, -1, -5}, up = {0, 1, 0},
	                 fov_y = 60, near = 0.05, far = 200, exposure = UNIT_EXPOSURE}
	sets: [3][1 + BUDGET]u32
	start := r.light_frame
	for take in 0 ..< 3 {
		scene_world(r, 1, true)
		if !testing.expect(t, scene_given(r, {floor}, nil, {}, {sky = {1, 1, 1}}), r.error) {return}
		for &first, frame in sets {
			if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
			current: [1 + BUDGET]u32
			if !testing.expect(t, rhi.buffer_read_slice(r.device, r.ddgi.chosen, 0, current[:])) {return}
			if !testing.expect_value(t, current[0], u32(BUDGET)) {return}
			slice.sort(current[1:])
			if take == 0 {first = current}
			testing.expectf(t, current == first, "different probes on take %d, frame %d", take, frame)
		}
	}
	testing.expect_value(t, r.light_frame, start + 3 * len(sets))
	expect_clean(t, f.device)
}

// When the volume moves with the camera, the new probes a pixel reads are
// gathered in the frame they come, and those none reads wait behind them,
// taking at most an eighth of the budget a frame while it moves; once it
// stops, all come before any probe their coming woke.
@(test)
render_probes_new_unread_wait_behind_those_read :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	settings.probe_budget = 48
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {60, 0.2, 60}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1.5, -6}, {60, 3, 0.2}), tint = {0.7, 0.6, 0.5}},
	}
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 3, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, instances, nil, sun, {sky = {0.2, 0.3, 0.5}})
	camera := Camera{position = {0, 2, 4}, forward = {0, -1, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 200, exposure = UNIT_EXPOSURE}
	// There are more cells overlapping the view than fit in the first update.
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	g := &r.ddgi
	view, proj, _ := camera_matrices(camera, 96.0 / 64.0)
	frustum := mm.frustum_from_matrix(proj * view)
	frame0 := u32(r.light_frame - 1)
	visible, marked, traced := 0, 0, 0
	for p, i in probes_read(t, r) {
		if p.frames.y == frame0 {marked += 1}
		if p.cell.xyz != probe_slot_cell_of(g, u32(i)) {continue}
		if p.frames.x != 0 {traced += 1}
		step := g.corners[u32(i) / (g.total / g.cascades)].w
		center := origin_cell(p.cell.xyz, f64(step), {})
		extent := Vec3{step, step, step}
		if p.frames.y == frame0 || mm.frustum_overlaps_aabb(frustum, {center - extent, center + extent}) {visible += 1}
	}
	testing.expectf(t, marked > 0 && marked < int(g.total), "first frame marked %d of %d probes", marked, g.total)
	testing.expect(t, traced > 0, "first traces must be distinct from untraced probes")
	testing.expect_value(t, visible, int(g.budget))
	for _ in 1 ..< 800 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expect(t, r.gi_warm_spread == 0, "the world is gathered")
	share := int(max(g.budget / 8, 1))
	before := probes_read(t, r)
	camera.position.x += 3 * settings.probe_spacing
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	after := probes_read(t, r)
	chosen := make([]u32, 1 + g.budget, context.temp_allocator)
	testing.expect(t, rhi.buffer_read_slice(r.device, g.chosen, 0, chosen))
	taken := make([]bool, g.total, context.temp_allocator)
	for slot in chosen[1:1 + min(chosen[0], g.budget)] {taken[slot] = true}
	frame := u32(r.light_frame - 1)
	read_new, read_waiting, unread, unread_taken := 0, 0, 0, 0
	for i in 0 ..< g.total {
		if before[i].cell.xyz == probe_slot_cell_of(g, i) {continue}
		if after[i].frames.y == frame {
			read_new += 1
			if !taken[i] {read_waiting += 1}
		} else {
			unread += 1
			if taken[i] {unread_taken += 1}
		}
	}
	testing.expectf(t, read_new > 0 && read_waiting == 0, "the new probes a pixel reads are gathered in the frame they come: %d of %d wait", read_waiting, read_new)
	testing.expectf(t, unread > share && unread_taken <= share, "the new probes none reads take at most %d of the budget: %d of %d", share, unread_taken, unread)
	// Once the volume stops the new ones come before those their coming woke,
	// which are traced once after they all came.
	frames := (unread + int(g.budget) - 1) / int(g.budget) + 4
	woken := 0
	for _ in 0 ..< frames {
		waiting := 0
		fresh := probes_read(t, r)
		// New: of another cell, or moved far in its own and untraced there (Probe.frames.x 0).
		for p, i in fresh {if p.cell.xyz != probe_slot_cell_of(g, u32(i)) || p.frames.x == 0 {waiting += 1}}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		if waiting < int(g.budget) {continue}
		rhi.device_wait_idle(r.device)
		testing.expect(t, rhi.buffer_read_slice(r.device, g.chosen, 0, chosen))
		for slot in chosen[1:1 + min(chosen[0], g.budget)] {if fresh[slot].cell.xyz == probe_slot_cell_of(g, slot) && fresh[slot].frames.x != 0 {woken += 1}}
	}
	testing.expectf(t, woken == 0, "while new probes wait, none of the others is traced: %d were", woken)
	stale := 0
	for p, i in probes_read(t, r) {if p.cell.xyz != probe_slot_cell_of(g, u32(i)) {stale += 1}}
	testing.expectf(t, stale == 0, "every new probe is gathered within %d frames of the volume stopping: %d are not", frames, stale)
	// After warm-up finishes, jumping to a new view and stopping must still fill
	// view-overlapping probes before off-view cells.
	testing.expect_value(t, r.gi_warm_spread, 0)
	camera.position.x += 200
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error) // moving frame
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error) // first still frame
	rhi.device_wait_idle(r.device)
	testing.expect(t, rhi.buffer_read_slice(r.device, g.chosen, 0, chosen))
	view, proj, _ = camera_matrices(camera, 96.0 / 64.0)
	frustum = mm.frustum_from_matrix(proj * view)
	jump_frame := u32(r.light_frame - 1)
	jumped := probes_read(t, r)
	visible_after_jump := 0
	taken_count := int(min(chosen[0], g.budget))
	for slot in chosen[1:1 + taken_count] {
		step := g.corners[slot / (g.total / g.cascades)].w
		center := origin_cell(probe_slot_cell_of(g, slot), f64(step), {})
		extent := Vec3{step, step, step}
		if jumped[slot].frames.y == jump_frame || mm.frustum_overlaps_aabb(frustum, {center - extent, center + extent}) {visible_after_jump += 1}
	}
	testing.expectf(t, taken_count == int(g.budget) && visible_after_jump == taken_count, "post-warmup jump still prioritizes visible probes: %d of %d visible", visible_after_jump, taken_count)
	expect_clean(t, f.device)
}

// Keep one traced corner awake under a full budget of new marked cells.
// The camera scrolls a cell while the narrow view still marks the same wall.
@(test)
render_scrolling_probes_leave_room_for_visible_corrections :: proc(t: ^testing.T) {
	BUDGET :: 8
	settings := test_settings()
	settings.taa, settings.contact_occlusion = false, false
	settings.probe_grid, settings.probe_spacing, settings.probe_budget = 16, 1, BUDGET
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 32, 32, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, 2.5}, {4, 4, 0.2}),
	                      tint = {1, 1, 1}}
	if !testing.expect(t, scene_given(r, {wall}, nil, {}, {sky = {1, 1, 1}}), r.error) {return}
	camera := Camera{position = {0.2, 0.2, 0}, forward = {0, 0, 1}, up = {0, 1, 0},
	                 fov_y = 2, near = 0.05, far = 20, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
	}
	r.gi_warm_spread = 0
	frame := u32(r.light_frame)
	probes := probes_read(t, r)
	correction := -1
	for &p, i in probes {
		if p.frames.y != frame - 1 {continue}
		if correction < 0 && p.frames.x != 0 {
			correction = i
			p.frames.x, p.frames.z = frame - 2, frame + 1
		} else {
			p.frames.x = 0
		}
	}
	if !testing.expect(t, correction >= 0) {return}
	if !testing.expect(t, rhi.buffer_upload(r.device, r.ddgi.probes, 0, slice_bytes(probes))) {return}
	camera.position.z -= 1
	if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
	after := probes_read(t, r)
	chosen: [1 + BUDGET]u32
	if !testing.expect(t, rhi.buffer_read_slice(r.device, r.ddgi.chosen, 0, chosen[:])) {return}
	if !testing.expect_value(t, chosen[0], u32(BUDGET)) {return}
	fresh, corrected := 0, 0
	for slot in chosen[1:] {
		if after[slot].frames.y != frame {continue}
		if int(slot) == correction {corrected += 1}
		if probes[slot].frames.x == 0 {fresh += 1}
	}
	testing.expect_value(t, fresh, BUDGET - 1)
	testing.expect_value(t, corrected, 1)
	expect_clean(t, f.device)
}

// A wall facing the sky, then a dark wall arrives behind the camera.
// The first light must not persist until every distant cell has been filled.
@(test)
render_visible_probes_follow_arriving_geometry_during_warmup :: proc(t: ^testing.T) {
	BUDGET :: 64
	settings := test_settings()
	settings.taa, settings.contact_occlusion = false, false
	settings.probe_grid, settings.probe_spacing, settings.probe_budget = 16, 1, BUDGET
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 32, 32, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	walls := [2]Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, 2.5}, {80, 80, 0.2}), tint = {1, 1, 1}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, -0.7}, {80, 80, 0.2}), tint = {0.001, 0.001, 0.001}},
	}
	if !testing.expect(t, scene_given(r, walls[:1], nil, {}, {sky = {1, 1, 1}}), r.error) {return}
	camera := Camera{position = {0.2, 0.2, 0}, forward = {0, 0, 1}, up = {0, 1, 0}, fov_y = 2, near = 0.05, far = 20, exposure = UNIT_EXPOSURE}
	frame := Frame_Desc{camera = camera, inspection = {mode = .Probes}}
	if !testing.expect(t, renderer_frame(r, frame), r.error) {return}
	pixels: [32][32][4]f16
	if !testing.expect(t, golden_read_texture(r.device, r.main.targets.display, slice.to_bytes(pixels[:]))) {return}
	open := f32(pixels[16][16].b)
	before := probes_read(t, r)
	if !testing.expect(t, scene_update(r, 1, walls[1:], true), r.error) {return}
	if !testing.expect(t, renderer_frame(r, frame), r.error) {return}
	rhi.device_wait_idle(r.device)
	chosen: [1 + BUDGET]u32
	if !testing.expect(t, rhi.buffer_read_slice(r.device, r.ddgi.chosen, 0, chosen[:])) {return}
	if !testing.expect_value(t, chosen[0], u32(BUDGET)) {return}
	fresh := 0
	for slot in chosen[1:] {if before[slot].frames.x == 0 {fresh += 1}}
	testing.expectf(t, fresh >= BUDGET / 2, "only %d of %d probes filled new cells", fresh, BUDGET)
	for _ in 0 ..< 5 {if !testing.expect(t, renderer_frame(r, frame), r.error) {return}}
	if !testing.expect(t, golden_read_texture(r.device, r.main.targets.display, slice.to_bytes(pixels[:]))) {return}
	closed := f32(pixels[16][16].b)
	testing.expectf(t, open > 0 && closed < open * 0.5, "blue light before %v, six frames after closure %v", open, closed)
	expect_clean(t, f.device)
}

// Mark and read with the spacing of each cascade, clamped by the eye distance.
// A wall at z = 2.9 m puts the two lookups on opposite sides of z = 2 m.
@(test)
render_probes_mark_and_sample_the_same_point_across_cascades :: proc(t: ^testing.T) {
	settings := test_settings()
	settings.taa, settings.contact_occlusion = false, false
	settings.probe_grid, settings.probe_spacing, settings.probe_rays = 16, 1, 32
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 32, 32, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, 3}, {4, 4, 0.2}), tint = {1, 1, 1}}
	if !testing.expect(t, scene_given(r, {wall}, nil, {}, {}), r.error) {return}
	camera := Camera{position = {0.2, 0.2, 0}, forward = {0, 0, 1}, up = {0, 1, 0}, fov_y = 2, near = 0.05, far = 20, exposure = UNIT_EXPOSURE}
	g := &r.ddgi
	Case :: struct {eye: f32, base: [2]i32}
	for c, k in ([4]Case{{-2.8, {2, 0}}, {2.2, {2, 1}}, {-3, {1, 0}}, {-3.8, {1, 0}}}) {
		if k == 1 {
			wall.transform = trs({0, 0, 2.5}, {4, 4, 0.2})
			if !testing.expect(t, scene_update(r, 0, {wall}), r.error) {return}
		}
		camera.position.z = c.eye
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		marked: [2][2]int
		for p, i in probes_read(t, r) {
			if p.frames.y != u32(r.light_frame - 1) {continue}
			level := u32(i) / (g.total / g.cascades)
			dz := probe_slot_cell_of(g, u32(i)).z - c.base[level]
			if dz == 0 || dz == 1 {marked[level][dz] += 1}
		}
		testing.expectf(t, marked == [2][2]int{{4, 4}, {4, 4}}, "eye z %v marked %v", c.eye, marked)
	}
	// The coarse lookup of the 2.4 m wall is at 1.2 m. On axis both probes face
	// the wall equally. The z = 2 and z = 0 rows contribute 60% and 40% in root space.
	desc := rhi.texture_desc(r.device, g.irradiance)
	atlas := make([][4]f16, desc.width * desc.height, context.temp_allocator)
	for i in 0 ..< g.total {
		color := [4]f16{1, 0, 0, 0}
		if probe_slot_cell_of(g, i).z == 0 {color = {0, 0, 1, 0}}
		start := ((i / g.per_row) * desc.width + i % g.per_row) * IRRADIANCE_TILE
		for y in u32(0) ..< IRRADIANCE_TILE {
			for x in u32(0) ..< IRRADIANCE_TILE {atlas[start + y * desc.width + x] = color}
		}
	}
	if !testing.expect(t, rhi.texture_upload(r.device, g.irradiance, slice.to_bytes(atlas), desc.width * 8)) {return}
	camera.position.x, camera.position.y = 0, 0
	if !testing.expect(t, renderer_frame(r, {camera = camera, offscreen = true, inspection = {mode = .Probes}}), r.error) {return}
	pixels: [32][32][4]f16
	if !testing.expect(t, golden_read_texture(r.device, r.main.targets.display, slice.to_bytes(pixels[:]))) {return}
	p := pixels[16][16]
	testing.expectf(t, abs(f32(p.r) - 0.36) < 0.01 && abs(f32(p.b) - 0.16) < 0.01, "coarse wall lookup gave %v", p)
	expect_clean(t, f.device)
}

// What the cull tested is what it drew and what it culled: every instance
// tested is visible, out of the view or occluded, and of the clusters the
// levels of those visible gave, those not drawn were culled.
expect_tested :: proc(t: ^testing.T, r: ^Renderer, loc := #caller_location) {
	tested, visible: Visible_Kind
	for kind in Draw_Kind {
		k, v := r.stats.tested_kinds[kind], r.stats.visible_kinds[kind]
		testing.expectf(t, k.clusters >= v.clusters && k.triangles >= v.triangles, "%v: tested %v, drawn %v", kind, k, v, loc = loc)
		tested.instances += k.instances
		visible.instances += v.instances
	}
	s := r.stats
	testing.expectf(t, tested.instances == visible.instances + s.culled_instances + s.occluded_instances, "tested %d: visible %d, culled %d, occluded %d", tested.instances, visible.instances, s.culled_instances, s.occluded_instances, loc = loc)
}

@(test)
render_culls_and_keeps_steady_frames_allocation_free :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.probe_budget = 64
	if !cube_fixture_init(t, &f, 64, 48, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.8, 0.2, 0.2}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, 30}, {1, 1, 1}), tint = {0.2, 0.8, 0.2}}, // behind the camera
	}
	lights := []Light_Desc{{position = {1, 2, 1}, color = {1, 0.9, 0.8}, intensity = 10 * math.PI, range = 10, indirect = 1, scattering = 1}}
	scene_given(r, instances, lights, {direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.2, 0.3, 0.5}})
	camera := Camera{position = {0, 1, 5}, forward = {0, -1, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expect_value(t, r.stats.culled_instances, u32(1))
	testing.expect_value(t, r.stats.visible_instances, u32(1))
	expect_tested(t, r)
	c := r.stats.commands
	testing.expectf(t, c.draws + c.indirect_records > 0 && c.dispatches > 0 && c.pipeline_binds > 0, "the frame counts what it recorded: %v", c)
	testing.expectf(t, r.stats.transient_bytes > 0 && r.stats.transient_bytes <= r.stats.transient_ring_bytes, "the frame took %d bytes of its ring of %d", r.stats.transient_bytes, r.stats.transient_ring_bytes)
	// The cull reports on the instance behind the camera without allocating.
	renderer_probe_set(r, 1)
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for _ in 0 ..< 4 {renderer_frame(r, {camera = camera})}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
	rhi.device_wait_idle(f.device)
	renderer_stats_of_last_frame(r)
	behind, held := renderer_instance_inspect(r, 1)
	testing.expectf(t, held && behind.cull == .Frustum && behind.level == -1 && behind.distance > 25, "the cube behind the camera is out of its frustum: %v", behind)
	expect_clean(t, f.device)
}


@(test)
render_two_phase_occlusion_culls_without_popping :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	camera := Camera{position = {0, 1, 6}, forward = {0, 0, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	hidden_cube := Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 1, -2}, {0.5, 0.5, 0.5}), tint = {0, 0.9, 0}, emission = {0, 2, 0}}
	wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 1, 2}, {6, 4, 0.2}), tint = {0.5, 0.5, 0.5}}
	sun := Sun_Desc{direction = {0.2, 1, 0.3}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, []Instance_Desc{wall, hidden_cube}, nil, sun, {sky = {0.2, 0.2, 0.2}})
	for _ in 0 ..< 5 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expectf(t, r.stats.occluded_instances == 1 && r.stats.visible_instances == 1, "wall hides the cube: occluded %d visible %d", r.stats.occluded_instances, r.stats.visible_instances)
	expect_tested(t, r)
	// What the cull did with each, as the inspection of an instance reads it back.
	probed :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera, instance: int) -> Instance_Inspect {
		renderer_probe_set(f.renderer, instance)
		for _ in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT + 1 {testing.expect(t, renderer_frame(f.renderer, {camera = camera}), f.renderer.error)}
		rhi.device_wait_idle(f.device)
		renderer_stats_of_last_frame(f.renderer)
		found, held := renderer_instance_inspect(f.renderer, instance)
		testing.expect(t, held)
		return found
	}
	wall_seen, cube_seen := probed(t, &f, camera, 0), probed(t, &f, camera, 1)
	renderer_probe_set(r, -1)
	testing.expectf(t, wall_seen.cull == .None && wall_seen.level >= 0 && wall_seen.distance > 0, "the wall is drawn: %v", wall_seen)
	testing.expectf(t, cube_seen.cull == .Occluded && cube_seen.level == -1, "the cube is behind it: %v", cube_seen)
	// Move the wall away: phase 0 still rejects the cube with last frame's
	// pyramid, phase 1 must rescue it in this very frame.
	wall.transform = trs({20, 1, 2}, {6, 4, 0.2})
	scene_given(r, []Instance_Desc{wall, hidden_cube}, nil, sun, {sky = {0.2, 0.2, 0.2}})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	cube := pixel(pixels, w, project(r, camera, {0, 1, -1.74}))
	testing.expectf(t, cube[1] > 150 && cube[0] < 120, "cube visible right after the occluder moved, got %v", cube)
	expect_clean(t, f.device)
}

@(private = "file")
region_mean :: proc(pixels: []u8, width, x0, y0, x1, y1: int) -> [3]f32 {
	sum: [3]f32
	for y in y0 ..< y1 {for x in x0 ..< x1 {sum += pixel(pixels, width, {x, y})}}
	return sum / f32((x1 - x0) * (y1 - y0))
}

// A floor, 48 posts on it and `count` point lights of `radius` over them that
// give the same light whatever their number: the field of the lights scene
// of the demo.
@(private = "file")
lights_field :: proc(f: ^Cube_Fixture, count: int, range: f32, height: f32 = 3.5, radius: f32 = 0, shadowless := false) {
	instances: [49]Instance_Desc
	instances[0] = {object_id = 1, mesh = f.cube, transform = trs({0, -0.15, 0}, {24, 0.3, 20}), tint = {0.4, 0.4, 0.4}}
	for i in 0 ..< 48 {
		instances[i + 1] = {object_id = u64(i + 2), mesh = f.cube, transform = trs({-9 + f32(i % 8) * 2.5, 0.7, -7 + f32(i / 8) * 2.5}, {0.8, 1.4, 0.8}), tint = {1, 1, 1}}
	}
	lights := make([]Light_Desc, count, context.temp_allocator)
	for &l, i in lights {
		x, z: u32
		for bit in 0 ..< uint(5) {
			x |= ((u32(i) >> (2 * bit)) & 1) << (4 - bit)
			z |= ((u32(i) >> (2 * bit + 1)) & 1) << (4 - bit)
		}
		l = {position = {-9 + 18 * (f32(x) + 0.5) / 32, height, -8 + 16 * (f32(z) + 0.5) / 32}, color = {1, 0.7, 0.4}, intensity = (2 * 256 / f32(count)) * math.PI, range = range, radius = radius, indirect = 1, scattering = 1, shadowless = shadowless}
	}
	scene_given(f.renderer, instances[:], lights, {}, {})
}

// How much more an image differs from another across the borders of the
// tiles of the direct light (8 pixels a side) than in
// the middle of them: the mean, over the pairs of neighbours along x and y
// either image lights, of how far the step from one to the other is from that
// of the reference, in levels of the 255 of a channel.
@(private = "file")
tile_steps :: proc(image, reference: []u8, width, height: int) -> (across, within: f32) {
	sums: [2]f64
	counts: [2]int
	for y in 0 ..< height {for x in 0 ..< width {
		for axis in 0 ..< 2 {
			at := x if axis == 0 else y
			if at == 0 || (at % 8 != 0 && at % 8 != 8 / 2) {continue}
			a, b := (y * width + x) * 4, (y * width + x - 1) * 4 if axis == 0 else ((y - 1) * width + x) * 4
			if max(reference[a], reference[a + 1], reference[a + 2], image[a], image[a + 1], image[a + 2]) < 8 {continue}
			which := 0 if at % 8 == 0 else 1
			for c in 0 ..< 3 {
				sums[which] += abs((f64(image[a + c]) - f64(image[b + c])) - (f64(reference[a + c]) - f64(reference[b + c])))
			}
			counts[which] += 3
		}
	}}
	return f32(sums[0] / f64(max(counts[0], 1))), f32(sums[1] / f64(max(counts[1], 1)))
}

// How far an image is from another, over the pixels either one lights: the
// mean of what it adds, and the root of the mean square of the difference,
// in levels of the 255 of a channel.
@(private = "file")
image_error :: proc(image, reference: []u8) -> (bias, rms: f32) {
	sum, squares: f64
	count := 0
	for i := 0; i < len(reference); i += 4 {
		if max(reference[i], reference[i + 1], reference[i + 2], image[i], image[i + 1], image[i + 2]) < 8 {continue}
		for c in 0 ..< 3 {
			d := f64(image[i + c]) - f64(reference[i + c])
			sum += d
			squares += d * d
		}
		count += 3
	}
	if count == 0 {return 0, 0}
	return f32(sum / f64(count)), f32(math.sqrt(squares / f64(count)))
}

// What the lighting approximates: the mean of `frames` frames of the
// reference of the lights, whose rays go to other points of the lights each
// frame. The settings of the renderer are those of the image it is compared
// with, without the temporal filter. The fixture has TEST_GENERATION.
@(private = "file")
reference_image :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera, frames: int, mode := Debug_View.None) -> (image: []u8, ok: bool) {
	r := f.renderer
	settings := r.settings
	reference := settings
	reference.taa = false
	testing.expect(t, renderer_apply_settings(r, reference))
	defer testing.expect(t, renderer_apply_settings(r, settings))
	sum: []f32
	defer delete(sum)
	for _ in 0 ..< frames {
		testing.expect(t, reference_frame(r, {camera = camera, inspection = {mode = mode}}, {.Lights}, nil), r.error)
		rhi.device_wait_idle(f.device)
		pixels, _, _, captured := golden_capture(r)
		testing.expect(t, captured, r.error)
		if !captured {return}
		if sum == nil {sum = make([]f32, len(pixels))}
		for value, i in pixels {sum[i] += f32(value)}
		delete(pixels)
	}
	image = make([]u8, len(sum))
	for value, i in sum {image[i] = u8(clamp(value / f32(frames) + 0.5, 0, 255))}
	return image, true
}

// Many more lights reach a pixel than it traces, and they have a size: what
// it shows is what every light gives through rays of its own to every point
// of it, and the same from a frame to the next. Without shadows, many more
// reach most cells of the grid of the lights than a list holds, over posts
// whose edges the tiles of the screen straddle: the pixels show what every
// light gives, with no step where a tile ends, whether its pixels sum the list
// of their cell or walk the tree.
@(test)
render_many_lights_match_their_reference :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 480, 300, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	camera := Camera{position = {16, 12, 18}, forward = {-16, -12, -18}, up = {0, 1, 0}, fov_y = 50, near = 0.1, far = 100, exposure = UNIT_EXPOSURE}
	for shadowless in ([2]bool{false, true}) {
		lights_field(&f, 1024, 8, radius = 0.1, shadowless = shadowless)
		reference, ok := reference_image(t, &f, camera, 8)
		if !ok {return}
		defer delete(reference)
		renderer_camera_cut(r)
		for _ in 0 ..< 16 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		lit, w, h, ok2 := golden_capture(r)
		testing.expect(t, ok2, r.error)
		if !ok2 {return}
		defer delete(lit)
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		rhi.device_wait_idle(f.device)
		next, _, _, ok3 := golden_capture(r)
		testing.expect(t, ok3, r.error)
		if !ok3 {return}
		defer delete(next)
		bias, rms := image_error(lit, reference)
		_, flicker := image_error(next, lit)
		testing.expectf(t, abs(bias) < 1.5 && rms < 8, "without shadows %v: a few rays give what every light gives: %v brighter, %v apart, of 255", shadowless, bias, rms)
		testing.expectf(t, flicker < 1.5, "without shadows %v: and the same from a frame to the next: %v of 255", shadowless, flicker)
		if shadowless {
			lists := r.stats.light_lists
			testing.expectf(t, lists.walked > 0 && lists.walked < lists.cells && lists.longest > 0 && lists.longest < abi.LIGHT_LIST_WORDS, "some cells of the grid list the lights and others walk them: %v", lists)
			across, within := tile_steps(lit, reference, w, h)
			testing.expectf(t, across < 1.25 * within + 0.5, "the steps across the borders of the tiles are %v of 255 from those of the reference, within the tiles %v", across, within)
		}
	}
	expect_clean(t, f.device)
}

// A scene has many more lights than the budget, and few of them reach each
// pixel: every one that does is lit with its own ray, as with a budget for
// many more.
@(test)
render_lights_that_few_reach_at_a_time_are_each_lit :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	// Without the jitter of the TAA, which the samples of a pixel follow: the two images differ by the budget alone.
	settings.taa = false
	if !cube_fixture_init(t, &f, 240, 150, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lights_field(&f, 64, 3, 2.6)
	camera := Camera{position = {16, 12, 18}, forward = {-16, -12, -18}, up = {0, 1, 0}, fov_y = 50, near = 0.1, far = 100, exposure = UNIT_EXPOSURE}
	images: [2][]u8
	defer for image in images {delete(image)}
	for budget, i in ([2]u32{8, LIGHT_CUT_MAX}) {
		settings.light_budget = budget
		testing.expect(t, renderer_apply_settings(r, settings))
		renderer_camera_cut(r)
		for _ in 0 ..< 32 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		ok: bool
		images[i], _, _, ok = golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
	}
	lit := 0
	for value in images[0] {lit += int(value > 32)}
	testing.expect(t, lit > len(images[0]) / 16, "the lights light the floor")
	_, rms := image_error(images[0], images[1])
	testing.expectf(t, rms < 0.5, "%v of 255 apart", rms)
	expect_clean(t, f.device)
}

// Lights that the tree adds up by groups give what they give one by one, the
// same from one frame to the next: a ring of lights with shadows; lights
// without them, one dim that reaches far among bright ones that reach a
// little, which a group of them lost beyond the mean of their ranges; a
// crowd of lights without them, more than a walk visits, under the sun; and
// a ceiling of downlights without them, of two widths, more than a walk
// visits, whose groups stand for them by the cones they shine in; and a few
// downlights, rectangles and tubes without them. Those without shadows also from a view across
// the floor, whose tiles span far and near ground and, where a post stands,
// the edges of it: the tiles give what the lights give, with no step where
// one ends. The few lights fit the lists of the cells of the grid of the
// lights, which their pixels sum; the many downlights are more than a list
// holds, and the pixels of those cells walk the tree (Stats.light_lists
// counts them).
@(test)
render_groups_of_lights_give_what_their_lights_give :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 64, 48, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	Case :: enum {Ring, Reaches, Crowd, Spots, Lamps}
	for c in Case {
		lights := make([dynamic]Light_Desc, context.temp_allocator)
		sun: Sun_Desc
		camera := Camera{position = {0, 6, 0.01}, forward = {0, -6, -0.01}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		// The view across the floor, and where its post stands; no post under the sun, whose shadow is not what is compared.
		across := Camera{position = {4, 1.2, 3}, forward = {-4, -1, -3}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		post := Vec3{1.2, 0.6, 0.6}
		// The part of the floor compared, from a corner to the other.
		low, high := Vec3{-2, 0, -1.5}, Vec3{2, 0, 1.5}
		switch c {
		case .Ring:
			for i in 0 ..< 24 {
				angle := f32(i) / 24 * 2 * math.PI
				radius := f32(1 + i % 3)
				append(&lights, Light_Desc{position = {math.cos(angle) * radius, 1.2, math.sin(angle) * radius}, color = {0.4 + 0.6 * f32(i % 2), 0.5, 0.4 + 0.6 * f32(i % 3) / 2}, intensity = 0.25 * math.PI, range = 6, indirect = 1, scattering = 1})
			}
		case .Reaches:
			for i in 0 ..< 12 {
				angle := f32(i) / 12 * 2 * math.PI
				append(&lights, Light_Desc{position = {-4.5 + 0.4 * math.cos(angle), 0.6, -4.5 + 0.4 * math.sin(angle)}, color = {1, 0.8, 0.6}, intensity = 2000, range = 1.5, indirect = 1, scattering = 1, shadowless = true})
			}
			append(&lights, Light_Desc{position = {-4.5, 0.6, -4.5}, color = {1, 0.9, 0.8}, intensity = 150, range = 350, indirect = 1, scattering = 1, shadowless = true})
			camera = {position = {0, 14, 0.01}, forward = {0, -14, -0.01}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
			across = {position = {5, 2.5, 5}, forward = {-9.5, -2.2, -9.5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
			post = {1.5, 0.6, 1.5}
			low, high = {-1, 0, -1}, {5, 0, 5}
		case .Crowd:
			for i in 0 ..< 256 {
				// Spread through a ball of 1 m by the golden angle.
				height := 1 - 2 * (f32(i) + 0.5) / 256
				inside := math.pow((f32(i % 16) + 0.5) / 16, f32(1) / 3)
				across := math.sqrt(1 - height * height) * inside
				angle := f32(i) * 2.3999632
				append(&lights, Light_Desc{position = {across * math.cos(angle), 1.8 + height * inside, across * math.sin(angle)}, color = {0.5 + 0.5 * f32(i % 2), 0.7, 0.5 + 0.5 * f32(i % 3) / 2}, intensity = 0.015 * math.PI, range = 8, radius = 0.02, indirect = 1, scattering = 1, shadowless = true})
			}
			sun = {direction = linalg.normalize(Vec3{0.3, 1, 0.2}), color = {1, 0.95, 0.9}, illuminance = 0.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
		case .Spots:
			// Downlights a metre apart over a ceiling of 15 by 15 m, of two widths.
			for i in 0 ..< 256 {
				x, z := f32(i % 16) - 7.5 + 0.1 * math.sin(f32(i) * 1.7), f32(i / 16) - 7.5 + 0.1 * math.cos(f32(i) * 2.3)
				append(&lights, Light_Desc{position = {x, 2.2 + 0.2 * f32(i % 3), z}, color = {0.5 + 0.5 * f32(i % 2), 0.7, 0.5 + 0.5 * f32(i % 3) / 2}, intensity = 0.1 * math.PI, range = 8, radius = 0.02, direction = {0, -1, 0}, cone = 0.55 if i % 2 == 0 else 0.75, inner = 0.8, indirect = 1, scattering = 1, shadowless = true})
			}
		case .Lamps:
			// Downlights a metre and a half apart, of two widths, and among them rectangles that face down and tubes.
			for i in 0 ..< 16 {
				x, z := (f32(i % 4) - 1.5) * 1.5 + 0.1 * math.sin(f32(i) * 1.7), (f32(i / 4) - 1.5) * 1.5 + 0.1 * math.cos(f32(i) * 2.3)
				light := Light_Desc{position = {x, 2.2 + 0.2 * f32(i % 3), z}, color = {0.5 + 0.5 * f32(i % 2), 0.7, 0.5 + 0.5 * f32(i % 3) / 2}, intensity = 0.4 * math.PI, range = 8, radius = 0.02, direction = {0, -1, 0}, cone = 0.55 if i % 2 == 0 else 0.75, inner = 0.8, indirect = 1, scattering = 1, shadowless = true}
				switch i % 5 {
				case 3: light.cone, light.axis, light.size, light.intensity = 0, {1, 0, 0}, {0.6, 0.4}, 1.5
				case 4: light.cone, light.axis, light.length = 0, {1, 0, 0}, 1
				}
				append(&lights, light)
			}
		}
		instances := [2]Instance_Desc {
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {1, 1, 1}},
			{object_id = 2, mesh = f.cube, transform = trs(post, {0.8, 1.2, 0.8}), tint = {1, 1, 1}},
		}
		scene_given(r, instances[:1 if c == .Ring || c == .Crowd else 2], lights[:], sun, {})
		views := [2]Camera{camera, across}
		for view, v in views[:1 if c == .Ring else 2] {
			exact, ok := reference_image(t, &f, view, 1, .Direct)
			if !ok {return}
			defer delete(exact)
			renderer_camera_cut(r)
			for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = view, inspection = {mode = .Direct}}), r.error)}
			rhi.device_wait_idle(f.device)
			grouped, w, h, ok2 := golden_capture(r)
			testing.expect(t, ok2, r.error)
			if !ok2 {return}
			defer delete(grouped)
			testing.expect(t, renderer_frame(r, {camera = view, inspection = {mode = .Direct}}), r.error)
			rhi.device_wait_idle(f.device)
			next, _, _, ok3 := golden_capture(r)
			testing.expect(t, ok3, r.error)
			if !ok3 {return}
			defer delete(next)
			if v == 0 {
				a, b := project(r, view, low), project(r, view, high)
				x0, y0, x1, y1 := min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y)
				reference := region_mean(exact, w, x0, y0, x1, y1)
				estimate := region_mean(grouped, w, x0, y0, x1, y1)
				testing.expectf(t, reference[0] > 40, "%v: direct light is visible: %v", c, reference)
				for k in 0 ..< 3 {
					testing.expectf(t, abs(estimate[k] - reference[k]) <= 0.04 * reference[k] + 2, "%v: channel %d: by groups %v, one by one %v", c, k, estimate, reference)
				}
			} else {
				steps, within := tile_steps(grouped, exact, w, h)
				testing.expectf(t, steps < 1.25 * within + 0.5, "%v: the steps across the borders of the tiles are %v of 255 from those of the reference, within the tiles %v", c, steps, within)
			}
			_, rms := image_error(grouped, exact)
			// The groups of downlights the walk keeps blur the edges of their cones on the floor.
			testing.expectf(t, rms < (5 if c == .Spots || c == .Lamps else 4), "%v, view %d: %v of 255 apart", c, v, rms)
			testing.expectf(t, slice.equal(next, grouped), "%v, view %d: the next frame is the same", c, v)
			lists := r.stats.light_lists
			#partial switch c {
			case .Reaches, .Lamps:
				testing.expectf(t, lists.walked == 0 && lists.longest > 0 && lists.longest <= u32(len(lights)), "%v, view %d: every cell lists at most one entry per lamp: %v", c, v, lists)
			case .Crowd:
				testing.expectf(t, lists.walked < lists.cells && lists.longest > 0 && lists.longest < abi.LIGHT_LIST_WORDS, "%v, view %d: cells list their lights: %v", c, v, lists)
			case .Spots:
				testing.expectf(t, lists.walked > 0 && lists.longest < abi.LIGHT_LIST_WORDS, "%v, view %d: cells with more lights than a list holds are counted: %v", c, v, lists)
			}
		}
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}

// The lights an extension writes on the GPU, as a pass of Simulate gives them
// (pass_dynamic_lights_copy) from a buffer of the world.
@(private = "file")
Test_Dynamic_Lights :: struct {
	lights: []Gpu_Light,
}

@(private = "file")
test_dynamic_lights_pass :: proc(s: ^Stage_Pass, user: rawptr) {
	d := (^Test_Dynamic_Lights)(user)
	desc := Extension_Buffer_Desc{name = "test dynamic lights", size = u64(1 + DYNAMIC_LIGHTS_MAX) * size_of(Gpu_Light)}
	if ok, _ := pass_buffer(s, 0, desc); !ok {return}
	header := Gpu_Light{position_range = {transmute(f32)u32(len(d.lights)), 0, 0, 0}}
	pass_buffer_write(s, desc, 0, &header, size_of(header))
	if len(d.lights) > 0 {pass_buffer_write(s, desc, size_of(Gpu_Light), raw_data(d.lights), len(d.lights) * size_of(Gpu_Light))}
	pass_dynamic_lights_copy(s, desc, 0, u32(len(d.lights)))
}

// A white light that reaches `range` from `position`.
@(private = "file")
test_dynamic_light :: proc(position: Vec3, range: f32, intensity: f32 = 4) -> Gpu_Light {
	return {position_range = {position.x, position.y, position.z, range}, color_intensity = {1, 1, 1, intensity}, direction_cone = {0, 0, 0, GPU_LIGHT_POINT}, size = {0.05, 0, 0, 0}, axis = {0, 0, 0, light_shares(1, 1)}}
}

// The lights an extension writes reach a point by the grid of their cells,
// with the same light as all of them give it: a point between two lights far
// apart reads none of them, one among a swarm of small ones reads those near
// it; and the grid of the frame before tells where a light was, also in the
// frame after the last that has them (dynamic_lights_probe.comp).
@(test)
render_dynamic_lights_reach_only_the_cells_of_their_spheres :: proc(t: ^testing.T) {
	f: Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !fixture_init(t, &f, 32, 16, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	camera := Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = UNIT_EXPOSURE}
	lights := make([dynamic]Gpu_Light, context.temp_allocator)
	append(&lights, test_dynamic_light({-20, 0, -5}, 2), test_dynamic_light({20, 0, -5}, 2), test_dynamic_light({500, 0, 0}, 30))
	// A swarm of 120 small lights in a box 6 m a side.
	seed := u32(7)
	for _ in 0 ..< 120 {
		at: Vec3
		for &c in at {
			seed = seed * 1664525 + 1013904223
			c = f32(seed >> 8) / f32(1 << 24) * 6 - 3
		}
		append(&lights, test_dynamic_light(at + {0, 5, -5}, 0.4, 0.5))
	}
	swarm :: proc(lights: []Gpu_Light, k: int) -> [4]f32 {return {lights[3 + k].position_range.x + 0.05, lights[3 + k].position_range.y, lights[3 + k].position_range.z, 0}}
	Probe :: struct {
		points: [16][4]f32,
		count:  u32,
		pad:    [3]u32,
	}
	Case :: struct {
		at:      [4]f32, // a point, and the half side of the box around it
		lit:     bool,   // a light reaches the point
		most:    f32,    // of the entries of its buckets it reads
		reach:   u32,    // a light reaches the box now (1), reached it in the frame before (2)
		what:    string,
	}
	Seen :: struct {probe: Probe, texels: [16][4]f16}
	draw :: proc(s: ^Stage_Pass, user: rawptr) {
		seen := (^Seen)(user)
		pipeline := pass_stage_pipeline(s, {stage = .Lit, shader = "dynamic_lights_probe", name = "dynamic lights probe"})
		if pipeline == 0 || !pass_resource(s, 0, .Image) {return}
		pass_pipeline(s, pipeline)
		if pass_params(s, &seen.probe, size_of(seen.probe)) {pass_dispatch(s, 1)}
	}
	frame :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, lights: []Gpu_Light, cases: []Case, asked := true) -> (seen: Seen, ok: bool) #optional_ok {
		r := f.renderer
		d := Test_Dynamic_Lights{lights = lights}
		for c, i in cases {seen.probe.points[i] = c.at}
		seen.probe.count = u32(len(cases))
		if asked {
			frame_dynamic_lights(r, u32(len(lights)))
			frame_node(r, {stage = .Simulate, name = "test_dynamic_lights_pass", record = test_dynamic_lights_pass, user = rawptr(&d)})
		}
		frame_node(r, {stage = .Lit, name = "draw", uses = {{resource = .Image, access = .Write}}, record = draw, user = rawptr(&seen)})
		if !testing.expect(t, fixture_frame(f, {camera = camera}), r.error) {return}
		image := make([][4]f16, int(r.main.targets.width * r.main.targets.height), context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(image))) {return}
		copy(seen.texels[:], image[:len(cases)])
		return seen, true
	}
	check :: proc(t: ^testing.T, seen: Seen, cases: []Case, when_: string) {
		for c, i in cases {
			grid, every, read, reach := f32(seen.texels[i].x), f32(seen.texels[i].y), f32(seen.texels[i].z), u32(f32(seen.texels[i].w))
			testing.expectf(t, abs(grid - every) <= 0.01 * every + 1e-6, "%s, %s: the grid gives %f, every light %f", when_, c.what, grid, every)
			testing.expectf(t, (every > 1e-4) == c.lit, "%s, %s: lit %v (%f)", when_, c.what, c.lit, every)
			testing.expectf(t, read <= c.most, "%s, %s: reads %.0f entries, at most %.0f", when_, c.what, read, c.most)
			testing.expectf(t, reach == c.reach, "%s, %s: reach %d, not %d", when_, c.what, reach, c.reach)
		}
	}
	// Its lights in the frame before as well.
	wide := swarm(lights[:], 7)
	wide.w = 6
	first := []Case {
		{{0, 0, -5, 0.5}, false, 0, 0, "between the two far apart"},
		{{-19.5, 0, -5, 0.2}, true, 2, 3, "by the first"},
		{{19.5, 0, -5, 0.2}, true, 2, 3, "by the second"},
		{{300, 0, 0, 1}, false, 0, 0, "far from all"},
		{swarm(lights[:], 0), true, 12, 3, "by a light of the swarm"},
		{swarm(lights[:], 40), true, 12, 3, "by another"},
		{swarm(lights[:], 119), true, 12, 3, "by the last"},
		{{0, 1, -5, 0}, false, 12, 0, "under the swarm"},
		{wide, true, 1000, 3, "a box wider than the cells of the swarm"},
	}
	frame(t, &f, camera, lights[:], first)
	seen, ok := frame(t, &f, camera, lights[:], first)
	if !ok {return}
	check(t, seen, first, "settled")
	// The first light moves away.
	lights[0] = test_dynamic_light({-20, 0, -15}, 2)
	moved := []Case {
		{{-19.5, 0, -5, 0.2}, false, 2, 2, "where the first was"},
		{{-19.5, 0, -14.5, 0.2}, true, 2, 1, "where the first is"},
		{{0, 0, -5, 0.5}, false, 0, 0, "between the two far apart"},
	}
	if seen, ok = frame(t, &f, camera, lights[:], moved); !ok {return}
	check(t, seen, moved, "moved")
	// The frame after the last that has them lights nothing, and knows where they were.
	gone := []Case {
		{{-19.5, 0, -14.5, 0.2}, false, 0, 2, "where the first was"},
		{swarm(lights[:], 0), false, 0, 2, "where the swarm was"},
		{{0, 0, -5, 0.5}, false, 0, 0, "between the two far apart"},
	}
	if seen, ok = frame(t, &f, camera, lights[:], gone, asked = false); !ok {return}
	check(t, seen, gone, "gone")
	// Then none, at no cost.
	testing.expect(t, !dynamic_lights_active(r) && dynamic_lights_of(r) == {})
	none := []Case{{swarm(lights[:], 0), false, 0, 0, "where the swarm was"}}
	if seen, ok = frame(t, &f, camera, lights[:], none, asked = false); !ok {return}
	check(t, seen, none, "none")
}

// A foreground object casts no shadow from lights without shadows: every
// unobstructed floor pixel inside an 8x8 tile straddling the object's depth
// silhouette must receive the same direct light as without the object (no 8x8
// blocky discontinuity where the cells of the grid near it overflow to a
// per-pixel walk), and the walk must stay close to the exact per-light
// reference without blowing up near un-opened groups.
@(test)
render_lights_without_shadows_agree_across_a_depth_edge :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 128, 96, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer

	lights := make([dynamic]Light_Desc, context.temp_allocator)
	// Deterministic mix of shadowless lights centered around the floor behind
	// the foreground post (z in [-4, 5]): bright orange wall lights spanning
	// the alley with a wide group radius, mid-alley fill lights that exceed
	// LIGHT_WALK_MAX visits on a per-pixel walk, plus short-range lights near
	// the foreground post (z = 8.5), where cells overflow to LIGHT_LIST_WALK.
	for i in 0 ..< 8 {
		side := f32(-1) if i % 2 == 0 else f32(1)
		append(&lights, Light_Desc{
			position   = {side * (8.0 + 2.0 * f32(i % 2)), 0.35, 0.5 + f32(i / 2) * 1.4},
			color      = {1, 0.45, 0.1},
			intensity  = 120 * math.PI,
			range      = 24,
			radius     = 0.08,
			indirect   = 1,
			scattering = 1,
			shadowless = true,
		})
	}
	for side in ([2]f32{-1, 1}) {
		append(&lights, Light_Desc{
			position   = {side * 45.0, 0.35, 2.0},
			color      = {1, 0.45, 0.1},
			intensity  = 0.1 * math.PI,
			range      = 24,
			radius     = 0.08,
			indirect   = 1,
			scattering = 1,
			shadowless = true,
		})
	}
	for i in 0 ..< 44 {
		x := (f32(i % 7) - 3.0) * 2.8 + 0.3 * math.sin(f32(i) * 1.7)
		z := 2.0 + (f32(i / 7) - 2.5) * 2.3 + 0.3 * math.cos(f32(i) * 2.3)
		rng := f32(5.5) if i % 3 == 0 else (f32(12.0) if i % 3 == 1 else f32(20.0))
		bright := (i % 11 == 0)
		inten := (f32(14.0) if bright else f32(0.25)) * math.PI
		col := Vec3{1, 0.5, 0.15} if bright else Vec3{0.3, 0.5, 1.0}
		l := Light_Desc{position = {x, 0.5 + 0.3 * f32(i % 6), z}, color = col, intensity = inten, range = rng, radius = 0.06, indirect = 1, scattering = 1, shadowless = true}
		if i % 2 == 1 {
			l.position.y += 0.4
			l.direction = linalg.normalize(Vec3{math.sin(f32(i) * 1.1) * 0.45, -1, math.cos(f32(i) * 1.3) * 0.45})
			l.cone = 0.8
			l.inner = 0.6
		}
		append(&lights, l)
	}
	for i in 0 ..< 64 {
		x := 0.35 + (f32(i % 8) - 3.5) * 0.25
		z := 8.5 + (f32(i / 8) - 3.5) * 0.25
		append(&lights, Light_Desc{
			position   = {x, 2.35 + 0.1 * f32(i % 4), z},
			color      = {0.5, 0.7, 1.0},
			intensity  = 0.2 * math.PI,
			range      = 1.6,
			radius     = 0.05,
			indirect   = 1,
			scattering = 1,
			shadowless = true,
		})
	}

	camera := Camera{position = {0, 2.2, 12}, forward = {0, -0.32, -1}, up = {0, 1, 0}, fov_y = 50, near = 0.1, far = 100, exposure = UNIT_EXPOSURE}
	post_pos := Vec3{0.35, 1.0, 8.5}
	post_size := Vec3{0.35, 2.0, 0.35}
	instances := [2]Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {32, 0.2, 32}), tint = {0.5, 0.5, 0.5}},
		{object_id = 2, mesh = f.cube, transform = trs(post_pos, post_size), tint = {0.5, 0.5, 0.5}},
	}

	// Render unobstructed floor without the foreground post.
	scene_given(r, instances[:1], lights[:], {}, {})
	exact, ok_ref := reference_image(t, &f, camera, 1, .Direct)
	if !ok_ref {return}
	defer delete(exact)
	renderer_camera_cut(r)
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Direct}}), r.error)}
	rhi.device_wait_idle(f.device)
	without_post, w, h, ok1 := golden_capture(r)
	testing.expect(t, ok1, r.error)
	if !ok1 {return}
	defer delete(without_post)

	// Render with the foreground post creating a sharp depth silhouette.
	scene_given(r, instances[:2], lights[:], {}, {})
	renderer_camera_cut(r)
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Direct}}), r.error)}
	rhi.device_wait_idle(f.device)
	with_post, _, _, ok2 := golden_capture(r)
	testing.expect(t, ok2, r.error)
	if !ok2 {return}
	defer delete(with_post)

	// Project the post's 8 corners to exclude pixels covered by the post itself.
	x0, y0, x1, y1 := w, h, 0, 0
	half := 0.5 * post_size
	for sx in ([2]f32{-1, 1}) {
		for sy in ([2]f32{-1, 1}) {
			for sz in ([2]f32{-1, 1}) {
				pt := project(r, camera, post_pos + {sx * half.x, sy * half.y, sz * half.z})
				x0 = min(x0, pt.x)
				y0 = min(y0, pt.y)
				x1 = max(x1, pt.x)
				y1 = max(y1, pt.y)
			}
		}
	}
	// Margin of 2 px around the projected post; still well inside the 8x8 tiles
	// straddling x0 and x1.
	x0 -= 2; y0 -= 2; x1 += 2; y1 += 2

	max_tile_diff := 0
	max_ref_diff := 0
	checked := 0
	for y in max(y0, 0) ..< min(y1, h) {
		for x in 0 ..< w {
			if x >= x0 && x <= x1 {continue}
			// Check floor pixels in the tiles straddling the post silhouette
			// and one tile beside them.
			tx := x / 8
			if tx < x0 / 8 - 1 || tx > x1 / 8 + 1 {continue}
			idx := (y * w + x) * 4
			if max(exact[idx], exact[idx + 1], exact[idx + 2]) < 4 {continue}
			checked += 1
			for c in 0 ..< 3 {
				max_tile_diff = max(max_tile_diff, abs(int(with_post[idx + c]) - int(without_post[idx + c])))
				max_ref_diff = max(max_ref_diff, abs(int(with_post[idx + c]) - int(exact[idx + c])))
			}
		}
	}
	testing.expect(t, checked > 32, "floor pixels inside silhouette-straddling tiles were checked")
	testing.expectf(t, max_tile_diff <= 1, "unobstructed floor pixels beside the depth edge changed by %d of 255 across the 8x8 tile", max_tile_diff)
	testing.expectf(t, max_ref_diff <= 24, "direct light beside the depth edge differed from exact reference by %d of 255", max_ref_diff)
	expect_clean(t, f.device)
}

// A pyramid 1 m across and 1.2 m high standing on its base, a flat face for
// each side, closed; open: with a triangle inside it whose edges no other
// face shares.
@(private = "file")
pyramid_mesh :: proc(r: ^Renderer, open: bool) -> (Mesh_Handle, bool) {
	apex := Vec3{0, 1.2, 0}
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [24]Mesh_Vertex
	indices: [24]u32
	count := 0
	face :: proc(vertices: ^[24]Mesh_Vertex, indices: ^[24]u32, count: ^int, a, b, c: Vec3) {
		n := linalg.normalize(linalg.cross(b - a, c - a))
		for p in ([3]Vec3{a, b, c}) {
			vertices[count^] = {position = p, normal = n, color = {1, 1, 1}}
			indices[count^] = u32(count^)
			count^ += 1
		}
	}
	for i in 0 ..< 4 {face(&vertices, &indices, &count, corners[(i + 1) % 4], corners[i], apex)}
	face(&vertices, &indices, &count, corners[0], corners[1], corners[2])
	face(&vertices, &indices, &count, corners[0], corners[2], corners[3])
	if open {face(&vertices, &indices, &count, {-0.2, 0.3, -0.2}, {0.2, 0.3, -0.2}, {0, 0.3, 0.2})}
	return mesh_add(r, vertices[:count], indices[:count])
}

// The maps draw only the faces of a closed caster turned toward the sun, the
// first a line of the light meets, and both faces of an open one: the closed
// pyramid adds its four sides to the finest level that draws it and the open
// one all seven triangles, and both cast the same shadow.
@(test)
render_closed_casters_draw_only_their_faces_toward_the_sun :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	closed, made := pyramid_mesh(r, false)
	open, opened := pyramid_mesh(r, true)
	if !testing.expect(t, made && opened) {return}
	sun := Sun_Desc{direction = linalg.normalize(Vec3{0.3, 1, 0.1}), color = {1, 1, 1}, illuminance = 3 * math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := Camera{position = {0, 4, 5}, forward = {0, -4, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	Case :: struct {mesh: Mesh_Handle, triangles: u32}
	cases := [3]Case{{closed, 0}, {closed, 4}, {open, 7}} // the first: the floor alone
	floor_rows: [abi.SHADOW_SUN_MAPS]Shadow_Map_Stats
	frames: [2][]u8
	defer for frame in frames {delete(frame)}
	for c, i in cases {
		instances := [2]Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
			{object_id = 2, mesh = c.mesh, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.6, 0.6, 0.6}},
		}
		testing.expect(t, scene_given(r, instances[:1 if i == 0 else 2], nil, sun, {sky = {0.2, 0.25, 0.35}}))
		for _ in 0 ..< 8 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		_, rows := shadow_stats(t, r)
		if i == 0 {
			floor_rows = rows
			continue
		}
		found := false
		for row, k in rows {
			if row.instances[.Static] == floor_rows[k].instances[.Static] {continue}
			drawn := row.rastered[.Static] - floor_rows[k].rastered[.Static]
			testing.expectf(t, drawn == c.triangles, "pyramid %d: the finest level that draws it, %d, drew %d of its triangles, not %d", i, k, drawn, c.triangles)
			found = true
			break
		}
		testing.expectf(t, found, "pyramid %d: no level drew it", i)
		frames[i - 1] = shadow_frame_read(t, r)
	}
	differ, alike := shadow_frames_alike(frames[0], frames[1])
	testing.expectf(t, alike, "the closed and the open pyramid cast shadows that differ in %d of %d values", differ, len(frames[0]))
	expect_clean(t, f.device)
}

// Where a point covers more of the ground than the penumbra at it, the sun
// tells the share of the point that is lit. A scene that reaches high
// towards the sun widens the search for blockers far past a narrow shadow:
// the inside of that shadow stays dark, with no part of the wide search
// lighting it.
@(test)
render_a_narrow_shadow_stays_dark_under_a_tall_scene :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	elevation := f32(38) * math.RAD_PER_DEG
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {40, 0.2, 40}), tint = {0.8, 0.7, 0.5}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.75, 0}, {0.4, 1.5, 0.4}), tint = {0.8, 0.6, 0.4}},
		// High towards the sun, its shadow far off the floor.
		{object_id = 3, mesh = f.cube, transform = trs({0, 150, -60}, {1, 1, 1}), tint = {0.5, 0.5, 0.5}},
	}
	sun := Sun_Desc{direction = {0, math.sin(elevation), -math.cos(elevation)}, color = {1, 1, 1}, illuminance = 3 * math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, instances, nil, sun, {sky = {0.2, 0.25, 0.35}})
	camera := Camera{position = {0, 3, 9}, forward = {0, -3, -8}, up = {0, 1, 0}, fov_y = 55, near = 0.05, far = 300, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 8 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	// Along the middle of the shadow of the post, and the floor beside it.
	lit := pixel(pixels, w, project(r, camera, {1.5, 0.001, 1.5}))
	for along in ([?]f32{0.6, 1.0, 1.4}) {
		shadow := pixel(pixels, w, project(r, camera, {0, 0.001, 0.2 + along}))
		testing.expectf(t, shadow[0] < 0.5 * lit[0], "the inside of the shadow %v m along it is %v, the lit floor %v", along, shadow, lit)
	}
	expect_clean(t, f.device)
}

// A light with a size blurs the shadow of a wall where the shadow falls far
// from it, and a light with none leaves it sharp.
@(test)
render_a_wider_light_casts_a_softer_shadow :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 256, 192, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The light is 2.5 m up, 1 m from a wall 1.5 m tall: the edge of its
	// shadow falls on the floor 2.75 m from under the light.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({1.1, 0.75, 0}, {0.2, 1.5, 6}), tint = {0.5, 0.5, 0.5}},
	}
	camera := Camera{position = {2.75, 6, 0.001}, forward = {0, -6, -0.001}, up = {0, 0, -1}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	widths: [2]f32
	for radius, i in ([2]f32{0, 0.3}) {
		scene_given(r, instances, []Light_Desc{{position = {0, 2.5, 0}, color = {1, 1, 1}, intensity = 30 * math.PI, range = 12, radius = radius, indirect = 1, scattering = 1}}, {}, {})
		renderer_camera_cut(r)
		for _ in 0 ..< 12 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		// Metres along the floor over which it goes from 10 % to 90 % of the
		// brightest it gets past the shadow, before the light falls off with the distance.
		values: [150]f32
		brightest := 0
		for &v, k in values {
			v = pixel(pixels, w, project(r, camera, {1.6 + 0.02 * f32(k), 0.001, 0}))[0]
			if v > values[brightest] {brightest = k}
		}
		dark, lit := values[0], values[brightest]
		testing.expectf(t, lit > dark + 40, "the wall casts a shadow: %f to %f", dark, lit)
		low, high := brightest, brightest
		for k := brightest; k >= 0; k -= 1 {
			if values[k] > dark + 0.9 * (lit - dark) {high = k}
			if values[k] > dark + 0.1 * (lit - dark) {low = k}
		}
		widths[i] = 0.02 * f32(high - low)
		// The penumbra crosses the border of two faces of the cube of the
		// light 2.5 m from under it, where the taps of each face read past it:
		// no step there.
		steepest := f32(0)
		for k in 1 ..< brightest {steepest = max(steepest, abs(values[k] - values[k - 1]))}
		testing.expectf(t, i == 0 || steepest < 0.15 * (lit - dark), "the penumbra steps by %f of %f across the border of two faces", steepest, lit - dark)
	}
	testing.expectf(t, widths[0] < 0.2, "a light with no size casts a sharp shadow: %f m of penumbra", widths[0])
	testing.expectf(t, widths[1] > 0.4 && widths[1] > 3 * widths[0], "a wide one, a soft shadow: %f m of penumbra, %f m with none", widths[1], widths[0])
	expect_clean(t, f.device)
}

// A mirror ball under a light with no size, its highlight about a pixel wide,
// the direct light taken at one pixel of each 2x2: each turn of the jitter of
// the TAA moves what the points see of it. The highlight gives the same light
// at every turn, of a light with shadows (the points take it) and of one
// without (the pixels do): none misses it, none counts it twice.
@(test)
render_a_highlight_gives_its_light_at_every_turn_of_the_jitter :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.direct_half_resolution = true
	if !cube_fixture_init(t, &f, 128, 96, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Direct})
	mirror := DEFAULT_MATERIAL
	mirror.base_color, mirror.metallic, mirror.roughness = {1, 1, 1}, 1, 0
	materials_set(r, {mirror})
	ball := ball_mesh(r)
	camera := Camera{position = {0, 0.4, 3}, forward = {0, -0.4, -3}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	texels: []f16
	defer delete(texels)
	for shadowless in ([2]bool{false, true}) {
		light := Light_Desc{position = {1.5, 2, 2}, color = {1, 1, 1}, intensity = 10 * math.PI, range = 20, indirect = 1, scattering = 1, shadowless = shadowless}
		scene_given(r, {{object_id = 1, mesh = ball, transform = linalg.MATRIX4F32_IDENTITY, material = 1, tint = {1, 1, 1}}}, {light}, {}, {sky = {0, 0, 0}})
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		if texels == nil {texels = make([]f16, int(r.main.targets.width * r.main.targets.height) * 4)}
		lights: [TAA_JITTER_PHASES]f32
		for &sum, turn in lights {
			r.main.turn = u64(turn)
			testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
			rhi.device_wait_idle(f.device)
			if !rhi.texture_read(f.device, r.main.targets.direct, slice.to_bytes(texels)) {
				testing.fail_now(t, "the direct light reads back")
			}
			for i := 0; i < len(texels); i += 4 {sum += 0.2126 * f32(texels[i]) + 0.7152 * f32(texels[i + 1]) + 0.0722 * f32(texels[i + 2])}
		}
		low, high, mean := lights[0], lights[0], f32(0)
		for sum in lights {low, high, mean = min(low, sum), max(high, sum), mean + sum / f32(len(lights))}
		testing.expectf(t, low > 0, "without shadows %v: the highlight shows: %v", shadowless, lights)
		// A tenth: a highlight a point misses or counts twice moves it by more.
		testing.expectf(t, high - low < 0.1 * mean, "without shadows %v: the highlight gives %v to %v over the turns of the jitter: %v", shadowless, low, high, lights)
	}
	expect_clean(t, f.device)
}

// The top of a box lies in the shadow of a roof, and no light faces its
// front. Seen low over the edge between them, the jitter of the TAA moves
// the pixels of the blocks of shadows from one face to the other: the top
// takes none of the light of the front, which nothing shadows.
@(test)
render_an_edge_takes_no_light_from_the_face_beyond_it :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	if !cube_fixture_init(t, &f, 256, 160, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.5, 0}, {6, 1, 1}), tint = {0.8, 0.8, 0.8}},
		{object_id = 3, mesh = f.cube, transform = trs({0, 3, -0.7}, {8, 0.2, 2.6}), tint = {0.5, 0.5, 0.5}},
	}
	sun := Sun_Desc{direction = {0, 1, -0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, instances, nil, sun, {sky = {0, 0, 0}})
	// Tilted, the edge crosses the rows of pixels.
	camera := Camera{position = {0, 1.6, 5}, forward = {0, -0.7, -5}, up = {0.08, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 24 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	brightest, floor: f32
	for _ in 0 ..< 8 {
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		rhi.device_wait_idle(f.device)
		pixels, w, h, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		floor = pixel(pixels, w, project(r, camera, {0, 0.001, 2}))[0]
		for i in 0 ..< 40 {
			edge := project(r, camera, {-2.4 + 0.12 * f32(i), 1, 0.5})
			for dy in -3 ..= 3 {
				y := edge.y + dy
				if y < 0 || y >= h {continue}
				c := pixel(pixels, w, {edge.x, y})
				brightest = max(brightest, c[0], c[1], c[2])
			}
		}
	}
	testing.expectf(t, floor > 100, "the sun lights the floor before the box: %f", floor)
	testing.expectf(t, brightest < 24, "the edge of the box stays dark: %f of 255 at its brightest", brightest)
	expect_clean(t, f.device)
}

// A light without shadows that moves refits its tree, and the cells of the
// grid of the lights list it again: its light follows it, with none left
// where it was.
@(test)
render_a_moving_light_without_shadows_is_listed_where_it_went :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	if !cube_fixture_init(t, &f, 64, 48, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {1, 1, 1}}
	camera := Camera{position = {0, 6, 0.01}, forward = {0, -6, -0.01}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for x in ([2]f32{-2, 2}) {
		lamp := Light_Desc{position = {x, 0.6, 0}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 1.5, indirect = 1, scattering = 1, shadowless = true}
		scene_given(r, []Instance_Desc{floor}, []Light_Desc{lamp}, {}, {})
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Direct}}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		under := pixel(pixels, w, project(r, camera, {x, 0.001, 0}))
		away := pixel(pixels, w, project(r, camera, {-x, 0.001, 0}))
		testing.expectf(t, under[0] > 40, "at %v the floor under the light is lit: %v", x, under)
		testing.expectf(t, away[0] < 4, "at %v the floor where it is not stays dark: %v", x, away)
		testing.expectf(t, r.stats.light_lists.cells > 0 && r.stats.light_lists.walked == 0, "at %v the cells list it: %v", x, r.stats.light_lists)
		testing.expect_value(t, r.scene.light_grid.words, int(r.scene.light_grid_list_rows) * LIGHT_GRID_LIST_WIDTH)
	}
	expect_clean(t, f.device)
}

@(test)
render_spot_light_lights_only_its_cone :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	if !cube_fixture_init(t, &f, 64, 48, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// 2 m above the floor, a 20 degree cone lights a disc of radius ~0.73 m.
	spot := Light_Desc{position = {0, 2, 0}, color = {1, 1, 1}, intensity = 8 * math.PI, range = 10, direction = {0, -1, 0}, cone = 20 * math.RAD_PER_DEG, inner = 0.8, indirect = 1, scattering = 1}
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {1, 1, 1}}
	scene_given(r, []Instance_Desc{floor}, []Light_Desc{spot}, {}, {})
	camera := Camera{position = {0, 6, 0.01}, forward = {0, -6, -0.01}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Direct}}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	inside := pixel(pixels, w, project(r, camera, {0, 0.001, 0}))
	outside := pixel(pixels, w, project(r, camera, {1.6, 0.001, 0}))
	testing.expectf(t, inside[0] > 60, "floor under the spot is lit, got %v", inside)
	testing.expectf(t, outside[0] < 4, "floor outside the cone is dark, got %v", outside)
	expect_clean(t, f.device)
}

// An invalid light contributes no cell beyond the grid of the placed light.
@(test)
render_a_light_with_no_place_takes_no_shadow_map :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	if !cube_fixture_init(t, &f, 64, 48, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lamp := Light_Desc{position = {0, 2, 0}, color = {1, 1, 1}, intensity = 8 * math.PI, range = 10, indirect = 1, scattering = 1}
	lost := lamp
	lost.position.x = math.nan_f32()
	floor := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {1, 1, 1}}
	scene_given(r, []Instance_Desc{floor}, []Light_Desc{lamp, lost}, {}, {})
	camera := Camera{position = {0, 6, 0.01}, forward = {0, -6, -0.01}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	testing.expect_value(t, r.scene.light_grid.size, light_grid_place(r.scene.lights[:1]).size)
	testing.expect_value(t, r.targets.shadow_atlas.depth, rhi.Texture(0))
	expect_clean(t, f.device)
}

// A light without shadows lights through the box that holds it, directly and
// by what the room around bounces, and a sun without them through the box in
// its way; neither takes a shadow map. With shadows the box keeps the light.
@(test)
render_a_light_without_shadows_lights_through_what_holds_it :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// A floor and the box, then the ceiling and walls of a room around them. The box is
	// larger than SMALL_INSTANCE_REACH: the rays of the probes see it.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {1, 1, 1}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1, 0}, {1.6, 1.6, 1.6}), tint = {0.5, 0.5, 0.5}},
		{object_id = 3, mesh = f.cube, transform = trs({0, 3.1, 0}, {6, 0.2, 6}), tint = {1, 1, 1}},
		{object_id = 4, mesh = f.cube, transform = trs({-3.1, 1.5, 0}, {0.2, 3.4, 6}), tint = {1, 1, 1}},
		{object_id = 5, mesh = f.cube, transform = trs({3.1, 1.5, 0}, {0.2, 3.4, 6}), tint = {1, 1, 1}},
		{object_id = 6, mesh = f.cube, transform = trs({0, 1.5, -3.1}, {6, 3.4, 0.2}), tint = {1, 1, 1}},
		{object_id = 7, mesh = f.cube, transform = trs({0, 1.5, 3.1}, {6, 3.4, 0.2}), tint = {1, 1, 1}},
	}
	lamp := Light_Desc{position = {0, 1, 0}, color = {1, 1, 1}, intensity = 20 * math.PI, range = 10, indirect = 1, scattering = 1}
	sun := Sun_Desc{direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
	inside := Camera{position = {0, 2.5, 2.5}, forward = {0, -2.5, -2.5}, up = {0, 1, 0}, fov_y = 70, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	above := Camera{position = {0, 6, 0.01}, forward = {0, -6, -0.01}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	Case :: struct {sun: bool, instances: []Instance_Desc, camera: Camera, at: Vec3}
	// Beside the box in the room, and in the shadow the box casts away from the sun.
	for c in ([]Case{{false, instances, inside, {2.4, 0.001, -2.2}}, {true, instances[:2], above, {-1.2, 0.001, 0}}}) {
		light: [2][2]f32 // with shadows and without: the direct light and the indirect one there
		maps: [2]int
		for shadowless, i in ([2]bool{false, true}) {
			lamp.shadowless, sun.shadowless = shadowless, shadowless
			testing.expect(t, scene_given(r, c.instances, nil if c.sun else []Light_Desc{lamp}, sun if c.sun else {}, {}), r.error)
			for mode, k in ([2]Debug_View{.Direct, .Indirect}) {
				for _ in 0 ..< 16 {testing.expect(t, renderer_frame(r, {camera = c.camera, inspection = {mode = mode}}), r.error)}
				rhi.device_wait_idle(f.device)
				pixels, w, _, ok := golden_capture(r)
				if !testing.expect(t, ok, r.error) {return}
				light[i][k] = pixel(pixels, w, project(r, c.camera, c.at))[0]
				delete(pixels)
			}
			maps[i] += int(r.targets.shadow_atlas.levels)
		}
		testing.expectf(t, light[0][0] < 4 && light[1][0] > 30, "sun %v: the direct light there, with shadows and without: %v", c.sun, light)
		// The sun lights the floor around both ways: what it bounces is near alike.
		if !c.sun {testing.expectf(t, light[0][1] < 4 && light[1][1] > 20, "the indirect light of the lamp there, with shadows and without: %v", light)}
		testing.expectf(t, (maps[0] > 0) == c.sun && maps[1] == 0, "sun %v: the maps with shadows and without: %v", c.sun, maps)
	}
	expect_clean(t, f.device)
}

@(test)
render_resize_and_settings_changes_stay_valid :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 64, 48, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lights := []Light_Desc{{position = {0, 2, 0}, color = {1, 1, 1}, intensity = 5 * math.PI, range = 8, indirect = 1, scattering = 1}, {position = {1, 2, 1}, color = {1, 0.5, 0.2}, intensity = 5 * math.PI, range = 8, indirect = 1, scattering = 1}}
	scene_given(r, []Instance_Desc{{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {4, 0.2, 4}), tint = {0.8, 0.8, 0.8}}}, lights, {}, {sky = {0.2, 0.3, 0.4}})
	camera := Camera{position = {0, 3, 4}, forward = {0, -3, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	renderer_resize(r, 80, 60)
	testing.expect(t, !r.targets.taa_valid && !r.targets.hiz_valid, "histories restart after a resize")
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	settings := r.settings
	settings.resolution = 30
	settings.light_budget = 0 // the lights of a cell are sampled from here on
	testing.expect(t, renderer_apply_settings(r, settings))
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expect_value(t, r.targets.width, u32(40))
	renderer_resize(r, 64, 48)
	settings.resolution = 1080
	testing.expect(t, renderer_apply_settings(r, settings))
	scene_given(r, nil, nil, {}, {}) // empty scene
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	// A 2x (Retina) drawable: window resolution output, scene at the point resolution.
	renderer_resize(r, 128, 96, 2, 2)
	testing.expect(t, r.targets.output_width == 128 && r.targets.width == 64 && r.targets.height == 48)
	ui := []Ui_Vertex{{position = {0, 0, 0}, color = {1, 1, 1, 1}}, {position = {64, 0, 0}, color = {1, 1, 1, 1}}, {position = {0, 48, 0}, color = {1, 1, 1, 1}}}
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = camera, ui = {{vertices = ui}}}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok && w == 128, r.error)
	if ok {
		defer delete(pixels)
		// The triangle covers the top-left quarter of the window in points.
		testing.expect(t, pixel(pixels, w, {10, 10})[0] > 250 && pixel(pixels, w, {120, 90})[0] < 250, "UI vertices are in points")
	}
	renderer_resize(r, 128, 96, 2, 1)
	testing.expect(t, r.targets.output_width==128 && r.targets.width==128 && r.targets.height==96, "Windows content scale keeps the scene at the drawable resolution")
	for _ in 0..<2 {testing.expect(t, renderer_frame(r,{camera=camera,ui={{vertices=ui}}}),r.error)}
	expect_clean(t, f.device)
}

@(test)
a_target_of_lines_scales_the_views_of_the_window_together :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.gi_enabled=false
    if !cube_fixture_init(t,&f,200,100,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{{object_id=1,mesh=f.cube,transform=trs({0,0,0},{1,1,1}),tint={1,1,1}}},nil,{},{use_background=true})
    camera:=Camera{position={0,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    target:=proc(t:^testing.T,r:^Renderer,settings:^Settings,lines:u32) {
        settings.resolution=lines
        testing.expect(t,renderer_apply_settings(r,settings^))
    }
    // A target over the lines of the window keeps a pixel per point.
    target(t,r,&settings,200)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==200 && r.targets.height==100)
    // Under them both sides shrink alike.
    target(t,r,&settings,50)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50 && r.targets.output_width==200)
    // Views side by side span the height of the window, and share its scale.
    views:=[2]Frame_View{{camera=camera,rect={0,0,100,100}},{camera=camera,rect={100,0,100,100}}}
    for _ in 0..<2 {testing.expect(t,renderer_frame(r,{views=views[:]}),r.error)}
    for view in r.views[:2] {testing.expect(t,view.targets.width==50 && view.targets.height==50 && view.targets.output_width==100)}
    // Never below the least render scale.
    target(t,r,&settings,1)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==50 && r.targets.height==25)
    // Nor above a pixel per point on a 2x drawable.
    target(t,r,&settings,1000)
    renderer_resize(r,200,100,2,2)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50)
    // Native: those the views span, a pixel per point. TAA resolves the image
    // at a pixel per point too, and the tonemap takes it to the drawable.
    target(t,r,&settings,20)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.height==20 && r.targets.resolved_height==50)
    target(t,r,&settings,RESOLUTION_NATIVE)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50)
    testing.expect(t,r.targets.resolved_width==100 && r.targets.resolved_height==50 && r.targets.output_width==200)
    // Automatic, 0 lines: the first step, which the points do not reach, draws them all.
    target(t,r,&settings,0)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50)
}

// A settings change starts again only what was made with the fields that
// changed, in every view: the rest keeps its targets, histories and probes.
@(test)
a_settings_change_starts_again_only_what_depends_on_it :: proc(t:^testing.T) {
    f:Cube_Fixture
    if !cube_fixture_init(t,&f,128,64,test_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    sun:=Sun_Desc{direction={0.2,1,0.1},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1}
    scene_given(r,{{object_id=1,mesh=f.cube,transform=trs({0,0.5,0},{1,1,1}),tint={1,1,1}}},nil,sun,{})
    camera:=Camera{position={0,3,5},forward={0,-3,-5},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    views:=[2]Frame_View{{camera=camera,rect={0,0,64,64}},{camera=camera,rect={64,0,64,64}}}
    Case :: struct {field:string,change:proc(s:^Settings),histories,volume,gather:bool}
    cases:=[]Case{
        {"lod_error_pixels",proc(s:^Settings) {s.lod_error_pixels=2},true,true,false},
        {"light_budget",proc(s:^Settings) {s.light_budget=4},true,true,true},
        {"sun_shadows",proc(s:^Settings) {s.sun_shadows=false},false,false,false},
    }
    for c in cases {
        for _ in 0..<4 {testing.expect(t,renderer_frame(r,{views=views[:]}),r.error)}
        before:=[2]rhi.Texture{r.views[0].targets.taa[0],r.views[1].targets.taa[0]}
        irradiance:=r.ddgi.irradiance
        testing.expectf(t,r.ddgi.valid && !r.scene.changes.all,"before %s the probes are settled",c.field)
        settings:=r.settings
        c.change(&settings)
        testing.expect(t,renderer_apply_settings(r,settings),r.error)
        for &view,i in r.views[:2] {
            kept:=view.targets.taa_valid
            testing.expectf(t,view.targets.taa[0]==before[i] && view.has_previous,"%s keeps the targets and the camera of view %d",c.field,i)
            testing.expectf(t,kept==c.histories,"%s: view %d keeps its histories: %v, not %v",c.field,i,kept,c.histories)
        }
        volume:=r.ddgi.valid && r.ddgi.irradiance==irradiance
        testing.expectf(t,volume==c.volume,"%s: the probe volume is kept: %v, not %v",c.field,volume,c.volume)
        testing.expectf(t,r.scene.changes.all==c.gather,"%s: the probes gather again: %v, not %v",c.field,r.scene.changes.all,c.gather)
    }
    expect_clean(t,f.device)
}

// Views of one size share the targets that live within the frame of each
// (targets_frame) and keep their own histories: each still shows what it sees.
// The window they cover keeps no scene of its own, and draws one again
// without them.
@(test)
views_of_one_size_share_the_targets_of_a_frame :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.taa=true
    if !cube_fixture_init(t,&f,128,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{
        {object_id=1,mesh=f.cube,transform=trs({-3,0,0},{2,2,2}),tint={1,0,0},emission={2,0,0}},
        {object_id=2,mesh=f.cube,transform=trs({3,0,0},{2,2,2}),tint={0,1,0},emission={0,2,0}},
    },nil,{direction={0.2,1,0.1},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{use_background=true})
    cameras:=[2]Camera{
        {position={-3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
        {position={3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
    }
    window:=&r.main.targets
    testing.expect(t,renderer_frame(r,{camera=cameras[0]}),r.error)
    testing.expect(t,window.taa[0]!=0 && window.depth!=0,"a window without views draws its scene")
    views:=[2]Frame_View{{camera=cameras[0],rect={0,0,64,64}},{camera=cameras[1],rect={64,0,64,64}}}
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{views=views[:]}),r.error)}
    testing.expect(t,window.ldr!=0 && window.taa[0]==0 && window.hiz[0]==0 && window.depth==0 && window.shadow_atlas.depth==0,"the window its views cover holds only what shows them")
    pixels,w,_,ok:=renderer_capture(r)
    testing.expect(t,ok)
    if ok {
        for view,index in views {
            center:=pixel(pixels,w,{int(view.rect.x+view.rect.z/2),int(view.rect.y+view.rect.w/2)})
            testing.expectf(t,center[index]>150 && center[index]-center[1-index]>100,"view %d shows %v",index,center)
        }
        delete(pixels)
    }
    a,b:=&r.views[0].targets,&r.views[1].targets
    shared,own:=targets_frame(&a.frame),targets_frame(&b.frame)
    for texture,i in shared {
        testing.expectf(t,texture==own[i],"the views share target %d of the frame",i)
        for other in shared[:i] {testing.expectf(t,texture==0 || texture!=other,"target %d of the frame of a view is one of its own",i)}
    }
    testing.expect(t,a.display!=0 && a.taa[0]!=b.taa[0] && a.hiz[0]!=b.hiz[0],"each view keeps its histories")
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{camera=cameras[0]}),r.error)}
    pixels,w,_,ok=renderer_capture(r)
    testing.expect(t,ok)
    if ok {
        center:=pixel(pixels,w,{64,32})
        testing.expectf(t,center[0]>150 && center[0]-center[1]>100,"the window without views shows %v",center)
        delete(pixels)
    }
    expect_clean(t,f.device)
}

@(test)
split_screen_preserves_views_and_composes_global_ui :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.gi_enabled=false
    settings.taa=true
    if !cube_fixture_init(t,&f,129,97,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{
        {object_id=1,mesh=f.cube,transform=trs({-3,0,0},{2,2,2}),tint={1,0,0},emission={2,0,0}},
        {object_id=2,mesh=f.cube,transform=trs({3,0,0},{2,2,2}),tint={0,1,0},emission={0,2,0}},
    },nil,{}, {use_background=true})
    cameras:=[2]Camera{
        {position={-3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
        {position={3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
    }
    ui_vertices:=[6]Ui_Vertex{
        {position={0,0,0},color={0,0,1,1}}, {position={129,0,0},color={0,0,1,1}}, {position={0,4,0},color={0,0,1,1}},
        {position={129,0,0},color={0,0,1,1}}, {position={129,4,0},color={0,0,1,1}}, {position={0,4,0},color={0,0,1,1}},
    }
    layers:=[]Ui_Layer{{vertices=ui_vertices[:]}}
    views:[VIEW_CAPACITY]Frame_View
    for index in 0..<2 {views[index]={disabled=true,rect={i32(129*index/2),0,i32(129*(index+1)/2-129*index/2),97}}}
    testing.expect(t,renderer_frame(r,{views=views[:2],ui=layers}),r.error)
    materials_set(r,{{base_color={1,1,1},roughness=0.7}})
    for count in 2..=4 {
        columns,rows:=2,count>2?2:1
        for index in 0..<count {
            x,y:=index%columns,index/columns
            left,top:=129*x/columns,97*y/rows
            views[index]={camera=cameras[index%2],rect={i32(left),i32(top),i32(129*(x+1)/columns-left),i32(97*(y+1)/rows-top)}}
        }
        frame:=Frame_Desc{views=views[:count],ui=layers}
        for _ in 0..<4 {testing.expect(t,renderer_frame(r,frame),r.error)}
        pixels,w,_,ok:=renderer_capture(r)
        testing.expect(t,ok)
        if ok {
            for view,index in views[:count] {
                center:=pixel(pixels,w,{int(view.rect.x+view.rect.z/2),int(view.rect.y+view.rect.w/2)})
                channel:=index%2
                testing.expectf(t,center[channel]>150 && center[channel]-center[1-channel]>100,"view %d shows %v",index,center)
            }
            testing.expect_value(t,pixel(pixels,w,{100,1}),[3]f32{0,0,255})
            if count==3 {testing.expect_value(t,pixel(pixels,w,{100,75}),[3]f32{})}
            delete(pixels)
        }
        for view,index in r.views[:count] {
            testing.expect(t,view.has_previous && view.targets.taa_valid)
            for other in 0..<index {testing.expect(t,view.targets.taa[0]!=r.views[other].targets.taa[0])}
        }
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        {
            context.allocator=mem.tracking_allocator(&tracker)
            for _ in 0..<3 {testing.expect(t,renderer_frame(r,frame),r.error)}
        }
        testing.expect_value(t,tracker.total_allocation_count,i64(0))
        mem.tracking_allocator_destroy(&tracker)
    }
    // A changed screen layer keeps the settled viewport and its histories.
    viewport:=Frame_Desc{views=views[:1],ui=layers,on_demand=true}
    for _ in 0..<40 {if !renderer_frame(r,viewport) {break}}
    before,turn:=r.frame,r.views[0].turn
    generation:=r.views[0].exposure_generation
    testing.expect(t,!renderer_frame(r,viewport) && r.error=="" && r.frame==before)
    for &v in ui_vertices {v.color={1,1,0,1}}
    testing.expect(t,renderer_frame(r,viewport),r.error)
    testing.expect(t,r.frame==before+1 && r.views[0].turn==turn && r.stats.views_reused>0)
    kept,width,_,captured:=renderer_capture(r)
    if testing.expect(t,captured) {
        testing.expect_value(t,pixel(kept,width,{100,1}),[3]f32{255,255,0})
        center:=pixel(kept,width,{32,24})
        testing.expect(t,center[0]>150 && center[0]-center[1]>100)
        delete(kept)
    }
    testing.expect(t,!renderer_frame(r,viewport) && r.error=="")
    views[0].camera=cameras[1]
    testing.expect(t,renderer_frame(r,viewport),r.error)
    testing.expect_value(t,r.views[0].turn,turn+1)
    testing.expect_value(t,r.views[0].exposure_generation,generation)
    // A frame without the scene or its kept image breaks continuity.
    testing.expect(t,renderer_frame(r,{ui_only=true,views=viewport.views,ui=layers}),r.error)
    testing.expect(t,renderer_frame(r,viewport),r.error)
    testing.expect_value(t,r.views[0].turn,u64(1))
    testing.expect_value(t,r.views[0].exposure_generation,generation+1)
    views[0].camera=cameras[0]
    for &v in ui_vertices {v.color={0,0,1,1}}
    settings.gi_enabled=true
    testing.expect(t,renderer_apply_settings(r,settings))
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{views=views[:],ui=layers}),r.error)}
    for view in r.views {
        testing.expect(t,view.targets.taa_valid)
    }
    for &view in views {view.disabled=true}
    testing.expect(t,renderer_frame(r,{views=views[:],ui=layers}),r.error)
    empty_pixels,empty_width,_,empty_ok:=renderer_capture(r)
    testing.expect(t,empty_ok)
    if empty_ok {
        testing.expect_value(t,pixel(empty_pixels,empty_width,{32,24}),[3]f32{})
        testing.expect_value(t,pixel(empty_pixels,empty_width,{100,1}),[3]f32{0,0,255})
        delete(empty_pixels)
    }
    testing.expect(t,renderer_frame(r,{camera=cameras[0]}),r.error)
    testing.expect_value(t,r.view_count,0)
    for view in r.views {testing.expect_value(t,view.targets.ldr,rhi.Texture(0))}
    expect_clean(t,f.device)
}

@(test)
camera_cuts_reset_screen_history_and_preserve_world_lighting_and_pipelines :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.taa=true
    if !cube_fixture_init(t,&f,64,48,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{{object_id=1,mesh=f.cube,transform=trs({},{1,1,1}),tint={0.8,0.8,0.8}}},nil,{}, {sky={0.2,0.3,0.4}})
    camera:=Camera{position={0,2,4},forward={0,-2,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
    rhi.device_wait_idle(f.device)
    pipelines,probes,irradiance:=r.pipelines,r.ddgi.probes,r.ddgi.irradiance
    testing.expect(t,r.has_previous && r.targets.taa_valid)
    r.targets.hiz_valid=true
    renderer_camera_cut(r)
    testing.expect(t,!r.has_previous && r.prev_jitter=={})
    testing.expect(t,!r.targets.taa_valid)
    testing.expect(t,!r.targets.hiz_valid)
    testing.expect_value(t,r.pipelines,pipelines)
    testing.expect_value(t,r.ddgi.probes,probes)
    testing.expect_value(t,r.ddgi.irradiance,irradiance)
    camera.position={4,1,0}
    testing.expect(t,renderer_frame(r,{camera=camera,camera_cut=true}),r.error)
    rhi.device_wait_idle(f.device)
    testing.expect(t,r.has_previous && r.targets.taa_valid)
    testing.expect_value(t,r.pipelines,pipelines)
    testing.expect_value(t,r.ddgi.probes,probes)
    expect_clean(t,f.device)
}

@(test)
render_many_overlapping_instances_stay_valid :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	// The tree of the instances is kept for rays traced by software.
	settings.trace_mode = .Software
	if !cube_fixture_init(t, &f, 48, 32, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Dense overlapping stacks make SAH leaves hold several instances, so the
	// TLAS references outnumber its nodes.
	instances := make([]Instance_Desc, 300)
	defer delete(instances)
	for &inst, i in instances {
		inst = {object_id = u64(i + 1), mesh = f.cube, transform = trs({f32(i % 3) * 0.05, f32(i / 3) * 0.01, 0}, {1, 1, 1}), tint = {0.5, 0.5, 0.5}}
	}
	scene_given(r, instances, nil, {direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}, {})
	camera := Camera{position = {0, 2, 5}, forward = {0, -1.5, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expect(t, len(r.scene.tlas_refs) == 300 && r.scene.tlas_ref_capacity >= 300)
	expect_clean(t, f.device)
}

// The depth pyramid keeps, in each texel, the farthest depth of the pixels it
// covers as the depth target holds it (the least reverse Z, 0 where nothing
// is), at sizes whose last texels cover part of their share: what lies past
// the view never takes the place of a pixel in it.
@(test)
render_the_depth_pyramid_keeps_the_farthest_depth_of_its_pixels :: proc(t: ^testing.T) {
	for size in ([3][2]u32{{250, 180}, {77, 45}, {64, 48}}) {
		f: Cube_Fixture
		settings := test_settings()
		settings.gi_enabled = false
		settings.taa = false
		if !cube_fixture_init(t, &f, size.x, size.y, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 8}), tint = {0.5, 0.5, 0.5}},
			{object_id = 2, mesh = f.cube, transform = trs({1, 0.6, 0}, {0.8, 1.2, 0.8}), tint = {1, 1, 1}},
			{object_id = 3, mesh = f.cube, transform = trs({-3, 6, -30}, {0.3, 0.3, 0.3}), tint = {1, 1, 1}},
		}
		scene_given(r, instances, nil, {}, {})
		camera := Camera{position = {0, 3, 9}, forward = {0, -0.25, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		v := &r.main.targets
		width, height := int(v.width), int(v.height)
		depth := make([]f32, width * height, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, v.depth, slice.to_bytes(depth)), rhi.device_error(f.device)) {return}
		pyramid := v.hiz[(r.main.frames - 1) % 2]
		desc := rhi.texture_desc(f.device, pyramid)
		below, below_size := depth, [2]int{width, height}
		empty := 0
		for value in depth {empty += int(value == 0)}
		testing.expectf(t, empty > 0 && empty < len(depth), "%v: the view shows the sky and surfaces: %d of %d pixels empty", size, empty, len(depth))
		for level in 0 ..< int(v.hiz_levels) {
			side := [2]int{int(max(desc.width >> u32(level), 1)), int(max(desc.height >> u32(level), 1))}
			copy := rhi.texture_create(f.device, {width = u32(side.x), height = u32(side.y), format = .R32_Float, usage = {.Sampled}, name = "pyramid level"})
			defer rhi.texture_destroy(f.device, copy)
			cmd := rhi.immediate_begin(f.device)
			rhi.cmd_copy_texture(cmd, pyramid, copy, u32(level), 0)
			if !testing.expect(t, rhi.immediate_end(f.device, cmd), rhi.device_error(f.device)) {return}
			texels := make([]f32, side.x * side.y, context.temp_allocator)
			if !testing.expect(t, rhi.texture_read(f.device, copy, slice.to_bytes(texels)), rhi.device_error(f.device)) {return}
			level_size := [2]int{(below_size.x + 1) / 2, (below_size.y + 1) / 2}
			wanted := make([]f32, level_size.x * level_size.y, context.temp_allocator)
			wrong := 0
			for y in 0 ..< level_size.y {
				for x in 0 ..< level_size.x {
					farthest := f32(1)
					for k in 0 ..< 4 {
						at := [2]int{2 * x + k % 2, 2 * y + k / 2}
						if at.x < below_size.x && at.y < below_size.y {farthest = min(farthest, below[at.y * below_size.x + at.x])}
					}
					wanted[y * level_size.x + x] = farthest
					wrong += int(texels[y * side.x + x] != farthest)
				}
			}
			testing.expectf(t, wrong == 0, "%v: %d texels of level %d of %v are not the farthest depth of their pixels", size, wrong, level, level_size)
			below, below_size = wanted, level_size
		}
		testing.expectf(t, below_size == {1, 1} && below[0] == 0, "%v: the last level is one texel, of the sky: %v %v", size, below_size, below[0])
		expect_clean(t, f.device)
	}
}

// What shows is never taken as hidden by the depth pyramid, not even by
// itself: a wall that fills the view head on, whose near face lies on its own
// box, near and a step before the far plane; cubes from a step past the near
// plane to the far one in front of such a wall, through a perspective and an
// orthographic camera; and a cube that crosses the near plane. Phase 0 tests
// against the pyramid of the frame before: in a still view it draws them all.
@(test)
render_occlusion_never_hides_what_shows :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 250, 180, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	Case :: enum {Wall_Near, Wall_Far, Perspective, Orthographic, Near_Plane}
	for c in Case {
		instances := make([dynamic]Instance_Desc, context.temp_allocator)
		camera := Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		switch c {
		case .Wall_Near, .Wall_Far:
			append(&instances, Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0.3, -0.2, -3.1 if c == .Wall_Near else -99.98}, {300, 300, 0.02}), tint = {0.5, 0.5, 0.5}})
		case .Perspective:
			// Each a twentieth of the height of the view, side by side across it.
			for i in 0 ..< 10 {
				distance := 0.3 + 10.9 * f32(i) if i < 9 else 99.2
				append(&instances, Instance_Desc{object_id = u64(i + 1), mesh = f.cube, transform = trs({(f32(i) - 4.5) * 0.09 * distance, 0, -distance}, 0.05 * distance), tint = {1, 1, 1}})
			}
			append(&instances, Instance_Desc{object_id = 11, mesh = f.cube, transform = trs({0, 0, -99.7}, {200, 200, 0.2}), tint = {0.5, 0.5, 0.5}})
		case .Orthographic:
			camera.projection, camera.height = .Orthographic, 12
			for i in 0 ..< 10 {
				append(&instances, Instance_Desc{object_id = u64(i + 1), mesh = f.cube, transform = trs({(f32(i) - 4.5) * 1.5, 0, -1 - 10.8 * f32(i)}, {1, 1, 1}), tint = {1, 1, 1}})
			}
			append(&instances, Instance_Desc{object_id = 11, mesh = f.cube, transform = trs({0, 0, -99.7}, {200, 200, 0.2}), tint = {0.5, 0.5, 0.5}})
		case .Near_Plane:
			append(&instances, Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0.4, 0, -0.2}, {0.6, 0.6, 0.6}), tint = {1, 1, 1}})
			append(&instances, Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 0, -6}, {12, 12, 0.2}), tint = {0.5, 0.5, 0.5}})
		}
		scene_given(r, instances[:], nil, {}, {sky = {0.2, 0.2, 0.2}})
		renderer_camera_cut(r)
		for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		stats := renderer_stats_of_last_frame(r)
		// What the pyramid of the frame before took as hidden phase 1 draws late.
		testing.expectf(t, stats.occluded_instances == 0 && stats.visible_instances == u32(len(instances)) && stats.visible_late == {}, "%v: every instance shows and on time: %d visible, %d occluded of %d, late %v", c, stats.visible_instances, stats.occluded_instances, len(instances), stats.visible_late)
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}

@(test)
render_occlusion_is_conservative_at_odd_resolutions :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	// 250x180: pyramid level 4 has 7 texels of 32 px plus a folded remainder,
	// so mapping UVs evenly lands one texel left of the true footprint.
	if !cube_fixture_init(t, &f, 250, 180, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The tall wall's right edge projects to pixel ~128. The box behind it is
	// visible at pixels ~130-141 and tall enough to be tested at level 5
	// (64 px texels): an even UV mapping reads only wall texels there.
	wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({-2.425, 1, 2}, {5, 20, 0.2}), tint = {0.3, 0.3, 0.3}}
	box := Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0.52, 1, -2}, {0.55, 2, 0.5}), tint = {0, 1, 0}, emission = {0, 3, 0}}
	scene_given(r, []Instance_Desc{wall, box}, nil, {}, {})
	camera := Camera{position = {0, 1, 6}, forward = {0, 0, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, h, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	green := 0
	for y in 0 ..< h {for x in 0 ..< w {c := pixel(pixels, w, {x, y}); if c[1] > 150 && c[1] - c[0] > 60 {green += 1}}}
	testing.expectf(t, green > 50, "the box next to the wall edge must be drawn (%d green pixels)", green)
	testing.expect_value(t, r.stats.occluded_instances, u32(0))
	expect_clean(t, f.device)
}

@(test)
render_taa_is_stable_on_static_scenes :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.resolution = 32
	settings.gi_enabled = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {8, 0.2, 8}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.6, 0}, {1.2, 1.2, 1.2}), tint = {0.9, 0.2, 0.1}},
	}
	scene_given(r, instances, nil, {direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.2, 0.3, 0.4}})
	camera := Camera{position = {2.5, 2.5, 3.5}, forward = {-2.5, -2, -3.5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 24 {renderer_frame(r, {camera = camera})}
	lo := make([]u8, 96 * 64 * 4)
	hi := make([]u8, 96 * 64 * 4)
	defer delete(lo)
	defer delete(hi)
	for i in 0 ..< len(lo) {lo[i] = 255}
	for _ in 0 ..< 6 {
		renderer_frame(r, {camera = camera})
		rhi.device_wait_idle(f.device)
		frame_pixels, _, _, ok := golden_capture(r)
		testing.expect(t, ok)
		if !ok {return}
		for v, i in frame_pixels {lo[i] = min(lo[i], v); hi[i] = max(hi[i], v)}
		delete(frame_pixels)
	}
	total := 0
	for i in 0 ..< len(lo) {total += int(hi[i]) - int(lo[i])}
	mean_range := f32(total) / f32(len(lo))
	testing.expectf(t, mean_range < 1, "static scene shimmers: mean temporal range %f", mean_range)
	expect_clean(t, f.device)
}

// A glowing globe with a light inside gives its light once: the rays that
// gather light leave the globe to the light, its emission and what its
// surface reflects of that light, and it gives what the light alone gives. A
// glowing box with no light in it, too large to be small (SMALL_INSTANCE_REACH),
// still lights what is around through them.
@(test)
render_gathered_light_leaves_a_lamp_to_its_light :: proc(t: ^testing.T) {
	camera := Camera{position = {0, 2.5, 4}, forward = {0, -1.9, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	cases := [3]struct {glowing, light, body: bool}{{true, true, true}, {false, true, false}, {true, false, true}}
	total: [3]f32
	for c, i in cases {
		f: Cube_Fixture
		settings := test_settings()
		settings.taa = false
		if !cube_fixture_init(t, &f, 128, 96, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
			{object_id = 2, mesh = f.cube, transform = trs({0, 2, -2}, {12, 4, 0.2}), tint = {0.8, 0.8, 0.8}},
			{object_id = 3, mesh = f.cube, transform = trs({0, 1, 0}, {0.4, 0.4, 0.4} if c.light else {1.6, 0.4, 1.6}), tint = {1, 1, 1}, emission = {20, 20, 20} if c.glowing else {}},
		}
		lights := []Light_Desc{{position = {0, 1, 0}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 8, radius = 0.2, indirect = 1, scattering = 1}}
		scene_given(r, instances if c.body else instances[:2], lights if c.light else nil, {}, {sky = {0, 0, 0}})
		for _ in 0 ..< 120 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels, w, h, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		for y in 0 ..< h {for x in 0 ..< w {
			p := pixel(pixels, w, {x, y})
			total[i] += p[0] + p[1] + p[2]
		}}
		expect_clean(t, f.device)
	}
	testing.expectf(t, abs(total[0] - total[1]) < 0.03 * total[1], "the lamp gives what its light gives: %v and %v", total[0], total[1])
	testing.expectf(t, total[2] > 0.2 * total[1], "a glowing box with no light lights around: %v against %v", total[2], total[1])
}

@(test)
render_highlight_outlines_silhouette_without_scene_rebuild :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Ray_Scene})
	style := Highlight_Style{colors = {0={0, 1, 0, 1}, 1={0, 0, 1, 1}, 2={1, 0, 1, 1}, 3={0, 0, 1, 1}}, width = 3}
	testing.expect(t, renderer_set_highlight_style(r, style))
	testing.expect(t, !renderer_set_highlight_style(r, {colors = {0={2, 0, 0, 1}}, width = 3}), "out of range colors are rejected")
	// A dark cube on a black background: green pixels can only be the outline.
	instances := []Instance_Desc{{object_id = 7, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}}}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 0, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	count_green :: proc(r: ^Renderer, t: ^testing.T, camera: Camera) -> (green: int, center_green: bool) {
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, w, h, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		for y in 0 ..< h {for x in 0 ..< w {c := pixel(pixels, w, {x, y}); if c[1] > 150 && c[0] < 80 && c[2] < 80 {green += 1}}}
		c := pixel(pixels, w, {w / 2, h / 2})
		center_green = c[1] > 150 && c[0] < 80
		return
	}
	plain, _ := count_green(r, t, camera)
	testing.expect_value(t, plain, 0)
	tlas_nodes := len(r.scene.tlas_nodes)
	instances[0].highlight = 1
	testing.expect(t, scene_update(r, 0, instances))
	testing.expect(t, !r.scene.tlas_dirty || !r.hardware_rt, "a highlight change does not rebuild the hardware TLAS")
	testing.expect_value(t, len(r.scene.tlas_nodes), tlas_nodes)
	outlined, center := count_green(r, t, camera)
	testing.expectf(t, outlined > 40, "the silhouette is outlined, got %d green pixels", outlined)
	testing.expect(t, !center, "the interior of the highlighted object is not tinted")
	instances[0].highlight = 0
	testing.expect(t, scene_update(r, 0, instances))
	cleared, _ := count_green(r, t, camera)
	testing.expect_value(t, cleared, 0)
	// A level with a fill coats the object in its color instead of outlining it: the fourth one, in blue.
	style.fill[3] = 0.8
	testing.expect(t, renderer_set_highlight_style(r, style))
	instances[0].highlight = 4
	testing.expect(t, scene_update(r, 0, instances))
	outlined, _ = count_green(r, t, camera)
	testing.expect_value(t, outlined, 0)
	coated, w, h, captured := golden_capture(r)
	testing.expect(t, captured, r.error)
	if captured {
		c := pixel(coated, w, {w / 2, h / 2})
		testing.expectf(t, int(c[2]) > 150 && int(c[2]) > 2 * int(c[0]) && int(c[2]) > 2 * int(c[1]), "the fourth level coats the object in blue, got %v", c)
		delete(coated)
	}
	expect_clean(t, f.device)
}

@(test)
render_extended_highlights_keep_each_agent_color_and_mirrored_winding :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.gi_enabled,settings.taa=false,false
    if !cube_fixture_init(t,&f,96,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    colors:=[6]Vec4{{121.0/255,203.0/255,178.0/255,1},{182.0/255,160.0/255,237.0/255,1},{229.0/255,181.0/255,120.0/255,1},{129.0/255,185.0/255,233.0/255,1},{236.0/255,149.0/255,177.0/255,1},{194.0/255,207.0/255,122.0/255,1}}
    style:=DEFAULT_HIGHLIGHT_STYLE
    for color,index in colors {style.colors[index+4]=color}
    testing.expect(t,renderer_set_highlight_style(r,style))
    camera:=Camera{position={0,0,4},forward={0,0,-4},up={0,1,0},fov_y=50,near=.05,far=100,exposure=UNIT_EXPOSURE}
    for color,index in colors {
        for mirrored in ([2]bool{false,true}) {
            instance:=Instance_Desc{object_id=1,mesh=f.cube,transform=trs({},{mirrored?-1:1,1,1}),tint={.1,.1,.1},emission={.12,.12,.12},highlight=u8(index+5)}
            scene_given(r,{instance},nil,{},{background={},use_background=true})
            for _ in 0..<3 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
            pixels,width,height,ok:=renderer_capture(r)
            testing.expect(t,ok,r.error)
            if !ok {return}
            found:=0
            for i in 0..<width*height {
                match:=true
                for channel in 0..<3 {match&&=abs(f32(pixels[i*4+channel])-color[channel]*255)<16}
                if match {found+=1}
            }
            center:=(height/2*width+width/2)*4
            testing.expectf(t,found>30,"highlight level %d has its own outline color, mirrored=%v, %d pixels",index+5,mirrored,found)
            testing.expectf(t,pixels[center]>25 && pixels[center]<110,"mirrored winding keeps the cube surface and outlines its exterior, got %d",pixels[center])
            delete(pixels)
        }
    }
    expect_clean(t,f.device)
}

@(test)
render_highlight_fill_coats_the_surface_without_an_outline :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	style := Highlight_Style{colors = {0={0, 1, 0, 1}, 1={0, 0, 1, 1}, 2={1, 0, 1, 1}}, width = 3, fill = {1=0.6}}
	testing.expect(t, renderer_set_highlight_style(r, style))
	testing.expect(t, !renderer_set_highlight_style(r, {colors = style.colors, width = 3, fill = {1=1.5}}), "an out of range fill is rejected")
	// A dark cube on a black background: blue pixels can only come from the highlight.
	instances := []Instance_Desc{{object_id = 7, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}, highlight = 2}}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 0, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	blue_at :: proc(r: ^Renderer, t: ^testing.T, camera: Camera, p: [2]int) -> f32 {
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return -1}
		defer delete(pixels)
		return pixel(pixels, w, p)[2]
	}
	center := project(r, camera, {0, 0, 0.5})
	edge := project(r, camera, {0.5, 0, 0.5})
	inside, outside := [2]int{edge.x - 4, edge.y}, [2]int{edge.x + 4, edge.y}
	testing.expectf(t, abs(blue_at(r, t, camera, center) - 0.6 * 255) < 30, "the whole surface takes the color at the fill opacity, got %v", blue_at(r, t, camera, center))
	testing.expectf(t, blue_at(r, t, camera, inside) > 100, "the coat reaches the edge of the silhouette, got %v", blue_at(r, t, camera, inside))
	testing.expectf(t, blue_at(r, t, camera, outside) < 20, "a filled level has no glow around it, got %v", blue_at(r, t, camera, outside))
	// The same level without a fill is an outline again.
	style.fill = {}
	testing.expect(t, renderer_set_highlight_style(r, style))
	testing.expectf(t, blue_at(r, t, camera, center) < 20, "an outlined level does not tint the interior, got %v", blue_at(r, t, camera, center))
	contour: f32
	for x in edge.x - 2 ..= edge.x + 2 {contour = max(contour, blue_at(r, t, camera, {x, edge.y}))}
	testing.expectf(t, contour > 100, "an outlined level draws its contour on the silhouette, got %v", contour)
	expect_clean(t, f.device)
}

@(test)
render_highlight_ignores_objects_in_front_of_the_selection :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 96, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	testing.expect(t, renderer_set_highlight_style(r, {colors = {0={0, 1, 0, 1}, 1={0, 0, 1, 1}, 2={1, 0, 1, 1}}, width = 3}))
	// A selected floor with an unselected box standing on it, seen from above,
	// unlit on black: green pixels can only be outline.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {4, 0.2, 4}), tint = {0.1, 0.1, 0.1}, highlight = 1},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.5, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}},
	}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 7, 0.01}, forward = {0, -7, -0.01}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	green :: proc(c: [3]f32) -> bool {return c[1] > 100 && c[0] < 80 && c[2] < 80}
	// Around the box, well inside the floor: no outline.
	lo, hi := project(r, camera, {-1.3, 0.001, -1.3}), project(r, camera, {1.3, 0.001, 1.3})
	inner := 0
	for y in min(lo.y, hi.y) ..= max(lo.y, hi.y) {for x in min(lo.x, hi.x) ..= max(lo.x, hi.x) {if green(pixel(pixels, w, {x, y})) {inner += 1}}}
	testing.expectf(t, inner == 0, "the box on the selected floor is not outlined, got %d green pixels", inner)
	// The floor's own silhouette is.
	edge := 0
	for y in 0 ..< w {for x in 0 ..< w {if green(pixel(pixels, w, {x, y})) {edge += 1}}}
	testing.expectf(t, edge > 40, "the floor silhouette is outlined, got %d green pixels", edge)
	expect_clean(t, f.device)
}

@(test)
render_game_outline_shows_behind_walls_as_its_style_says :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.gi_enabled = false
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 96, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	testing.expect(t, renderer_set_highlight_style(r, {colors = {0={0, 1, 0, 1}}, width = 3, behind = {0 ..< 16 = 1}}))
	style := Highlight_Style{colors = {0={1, 0, 0, 1}}, width = 3, behind = {0=1}}
	testing.expect(t, renderer_set_outline_style(r, style))
	testing.expect(t, !renderer_set_outline_style(r, {width = 3, behind = {0=2}}), "an out of range opacity is rejected")
	// A box behind a wall, both dark on black: red pixels can only be the
	// game's outline of the box, green ones the editor's.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}, highlight = outline_level(1)},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, 1.5}, {3, 3, 0.1}), tint = {0.1, 0.1, 0.1}},
	}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 0, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	count :: proc(r: ^Renderer, t: ^testing.T, camera: Camera) -> (red, green: int) {
		for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, w, h, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		for y in 0 ..< h {for x in 0 ..< w {
			c := pixel(pixels, w, {x, y})
			if c[0] > 150 && c[1] < 80 && c[2] < 80 {red += 1}
			if c[1] > 150 && c[0] < 80 && c[2] < 80 {green += 1}
		}}
		return
	}
	red, green := count(r, t, camera)
	testing.expectf(t, red > 40 && green == 0, "the box behind the wall shows its outline: %d red, %d green", red, green)
	style.behind[0] = 0
	testing.expect(t, renderer_set_outline_style(r, style))
	red, green = count(r, t, camera)
	testing.expectf(t, red == 0, "a style that shows nothing behind other surfaces is hidden by the wall: %d red", red)
	instances[0].highlight, instances[1].highlight = 1, 0
	testing.expect(t, scene_update(r, 0, instances))
	red, green = count(r, t, camera)
	testing.expectf(t, green > 40 && red == 0, "the editor's level is drawn in place of the game's: %d green, %d red", green, red)
	expect_clean(t, f.device)
}

// Isolated GPU regression: a static editor silhouette must not inherit TAA
// jitter, Retina texel density or scene-resolution changes. A coplanar object
// also cannot toggle its occlusion attenuation or create another silhouette.
@(test)
render_highlight_is_stable_with_retina_taa_downscale_and_coplanar_geometry :: proc(t: ^testing.T) {
    f: Cube_Fixture
    settings := test_settings()
    settings.gi_enabled = false
    settings.taa = true
    settings.resolution = 40
    if !cube_fixture_init(t, &f, 256, 160, settings) {return}
    defer fixture_destroy(&f)
    r := f.renderer
    renderer_resize(r, 256, 160, 2, 2)
    testing.expect(t, renderer_set_highlight_style(r, {colors = {0={0,1,0,1}}, width = 3}))
    instances := []Instance_Desc{
        {object_id = 1, mesh = f.cube, transform = trs({0,0,0}, {1,1,1}), tint = {}, highlight = 1},
        {object_id = 2, mesh = f.cube, transform = trs({0,0,0.0001}, {1,1,1}), tint = {}},
    }
    scene_given(r, instances, nil, {}, {background = {}, use_background = true})
    camera := Camera{position = {0,0,4}, forward = {0,0,-4}, up = {0,1,0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
    reference: []u8
    defer delete(reference)
    for variant in 0 ..< 3 {
        if variant == 1 {r.settings.resolution = 1080; renderer_resize(r, 256, 160, 2, 2)}
        if variant == 2 {instances[1].hidden = true; scene_given(r, instances, nil, {}, {background = {}, use_background = true})}
        for _ in 0 ..< 8 {
            testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
            rhi.device_wait_idle(r.device)
            pixels, w, h, ok := golden_capture(r)
            testing.expect(t, ok, r.error)
            if !ok {return}
            testing.expect_value(t, r.targets.highlight_width, u32(128))
            testing.expect_value(t, r.targets.highlight_height, u32(80))
            if reference == nil {
                reference = make([]u8, w * h)
                for i in 0 ..< w * h {reference[i] = pixels[i * 4 + 1]}
            } else {
                changed := 0
                for i in 0 ..< w * h {if abs(int(reference[i]) - int(pixels[i * 4 + 1])) > 1 {changed += 1}}
                testing.expectf(t, changed == 0, "editor coat is static through jitter, downscale and coplanar occlusion: %d changed pixels in variant %d", changed, variant)
            }
            delete(pixels)
        }
    }
    expect_clean(t, f.device)
}

@(test)
render_mesh_added_under_software_tracing_gets_its_native_structure_when_hardware_returns :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 64, 48, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Only a device with ray queries has native structures to build.
	if !r.hardware_rt_verified || !SOFTWARE_TRACER {return}
	camera := Camera{position = {0, 4, 6}, forward = {0, -4, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	sun := Sun_Desc{direction = {0.2, 1, 0.1}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, {{object_id = 1, mesh = f.cube, transform = trs({0, 0.5, 0}, {1, 1, 1}), tint = {1, 1, 1}}}, nil, sun, {})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	testing.expect(t, r.scene.meshes[f.cube].rays[0].blas != 0)
	settings := r.settings
	settings.trace_mode = .Software
	testing.expect(t, renderer_apply_settings(r, settings))
	vertices, indices := cube_mesh()
	late, added := mesh_add(r, vertices[:], indices[:])
	testing.expect(t, added)
	// One that waits for an instance holds back neither the switch nor any structure.
	geometry, built := uploads_grid(2)
	testing.expect(t, built)
	ahead := Mesh_Ahead{on_show = true}
	waiting, kept := mesh_add_geometry(r, geometry, nil, &ahead)
	testing.expect(t, kept)
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, 0.5, 0}, {1, 1, 1}), tint = {1, 1, 1}},
		{object_id = 2, mesh = late, transform = trs({0, -0.1, 0}, {8, 0.2, 8}), tint = {1, 1, 1}},
		{object_id = 3, mesh = waiting, transform = trs({2, 0.5, 0}, {1, 1, 1}), tint = {1, 1, 1}},
	}
	scene_given(r, instances[:2], nil, sun, {})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	testing.expect(t, r.scene.meshes[late].rays[0].blas == 0, "software tracing builds no native structure")
	settings.trace_mode = .Hardware
	testing.expect(t, renderer_apply_settings(r, settings))
	testing.expect(t, r.hardware_rt)
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	testing.expect(t, r.scene.meshes[late].rays[0].blas != 0, "the mesh rays did not have is built when they are traced by hardware again")
	testing.expect(t, r.scene.meshes[waiting].rays[0].blas == 0, "nothing shows it")
	scene_given(r, instances, nil, sun, {})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	testing.expect(t, r.scene.meshes[waiting].rays[0].blas != 0 && r.scene.instances[2].meta.w & INSTANCE_FLAG_HIDDEN == 0, "the frame that shows it has its structure")
	expect_clean(t, f.device)
}

@(test)
render_mesh_added_under_hardware_tracing_gets_its_software_tree_when_software_returns :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 64, 48, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	if !r.hardware_rt || !SOFTWARE_TRACER {return}
	camera := Camera{position = {0, 4, 6}, forward = {0, -4, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	sun := Sun_Desc{direction = {0.2, 1, 0.1}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	vertices, indices := cube_mesh()
	late, added := mesh_add(r, vertices[:], indices[:])
	testing.expect(t, added)
	testing.expect(t, r.scene.meshes[f.cube].rays[0].bvh_node_count == 0 && r.scene.meshes[late].rays[0].bvh_node_count == 0 && len(r.scene.blas_nodes) == 0, "rays traced by hardware keep no software tree")
	// The first software frame needs more nodes and references than the initial buffers.
	instances: [160]Instance_Desc
	for &inst, i in instances {
		inst = {object_id = u64(i + 1), mesh = f.cube if i == 0 else late,
				transform = trs({f32(i % 16), 0.5, f32(i / 16)}, {1, 1, 1}), tint = {1, 1, 1}}
	}
	scene_given(r, instances[:], nil, sun, {})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	settings := r.settings
	settings.trace_mode = .Software
	testing.expect(t, renderer_apply_settings(r, settings))
	testing.expect(t, !r.hardware_rt)
	for _ in 0 ..< 3 {
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		testing.expect(t, r.scene.tlas_node_capacity >= len(r.scene.tlas_nodes))
		testing.expect(t, r.scene.tlas_ref_capacity >= len(r.scene.tlas_refs))
	}
	rhi.device_wait_idle(f.device)
	s := &r.scene
	for mesh in ([2]Mesh_Handle{f.cube, late}) {
		record := s.meshes[mesh]
		testing.expect(t, record.rays[0].bvh_node_count > 0, "every mesh has its software tree when rays are traced by software again")
		nodes := make([]Gpu_Bvh_Node, int(record.rays[0].bvh_node_count))
		defer delete(nodes)
		triangles := make([]Gpu_Bvh_Triangle, int(record.rays[0].triangle_count))
		defer delete(triangles)
		testing.expect(t, rhi.buffer_read_slice(f.device, s.blas_node_buffer, u64(record.rays[0].bvh_root) * size_of(Gpu_Bvh_Node), nodes))
		testing.expect(t, rhi.buffer_read_slice(f.device, s.blas_triangle_buffer, u64(record.rays[0].triangle_offset) * size_of(Gpu_Bvh_Triangle), triangles))
		distance, primitive := bvh_ray_triangles(nodes, triangles, {0.1, 5, 0.2}, {0, -1, 0}, 10)
		testing.expectf(t, primitive >= 0 && abs(distance - 4.5) < 1e-4, "the top of the cube in the tree of mesh %d: %d at %f", mesh, primitive, distance)
	}
	tlas := make([]Gpu_Bvh_Node, len(s.tlas_nodes))
	defer delete(tlas)
	testing.expect(t, rhi.buffer_read_slice(f.device, s.tlas_node_buffer, 0, tlas))
	testing.expect(t, mem.compare(mem.slice_to_bytes(tlas), mem.slice_to_bytes(s.tlas_nodes[:])) == 0, "the tree of instances goes to the GPU with the rays that walk it")
	expect_clean(t, f.device)
}

// ---------------------------------------------------------------- tracers

// Whether r has every pipeline of the rays of tracer, and none of the other
// tracer's when only is set.
@(private = "file")
tracer_made :: proc(t: ^testing.T, r: ^Renderer, tracer: Pipeline_Rays, only: bool, loc := #caller_location) {
	testing.expectf(t, tracer_missing(r, tracer) == "", "the pipeline %s of rays traced by %v is made", tracer_missing(r, tracer), tracer, loc = loc)
	if !only {return}
	list: Pipeline_List
	pipelines_list(r, &list)
	for item in list.items[:list.count] {
		other := item.rays != .Any && item.rays != tracer
		testing.expectf(t, !other || item.target^ == 0, "the pipeline %s of rays traced by %v is not made while they are traced by %v", pipeline_name(r, item), item.rays, tracer, loc = loc)
	}
}

// A slab over a floor in the sun: the floor under it is darker than the
// floor in the open only if the frame traced the shadow rays.
@(private = "file")
tracer_frame_shadows :: proc(t: ^testing.T, r: ^Renderer, cube: Mesh_Handle, loc := #caller_location) {
	instances := []Instance_Desc{
		{object_id = 1, mesh = cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
	}
	scene_given(r, instances, nil, {direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.3, 0.4, 0.6}})
	camera := Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error, loc = loc)}
	rhi.device_wait_idle(r.device)
	pixels, w, _, ok := renderer_capture(r)
	testing.expect(t, ok, r.error, loc = loc)
	if !ok {return}
	defer delete(pixels)
	shadow := pixel(pixels, w, project(r, camera, {0, 0.001, 0.8}))
	lit := pixel(pixels, w, project(r, camera, {3.5, 0.001, 2.5}))
	testing.expectf(t, lit[0] > shadow[0] + 40, "rays traced by hardware %v: the lit floor %v is brighter than the shadowed floor %v", r.hardware_rt, lit, shadow, loc = loc)
}

@(private = "file")
tracer_settings :: proc(mode: Trace_Mode) -> Settings {
	s := DEFAULT_SETTINGS
	s.trace_mode = mode
	s.gi_enabled = false
	return s
}

@(test)
a_device_makes_only_the_pipelines_of_the_tracer_it_uses_and_the_other_ones_on_a_switch :: proc(t: ^testing.T) {
	if !SOFTWARE_TRACER {return}
	for start in ([]Trace_Mode{.Auto, .Software}) {
		f: Cube_Fixture
		if !cube_fixture_init(t, &f, 192, 128, tracer_settings(start)) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		if !r.hardware_rt_verified {
			fmt.eprintln("tracer switch skipped: the device has no ray queries that pass the self-test")
			return
		}
		first: Pipeline_Rays = .Hardware if start == .Auto else .Software
		testing.expect_value(t, r.hardware_rt, first == .Hardware)
		tracer_made(t, r, first, only = true)
		tracer_frame_shadows(t, r, f.cube)
		for mode in ([]Trace_Mode{.Software if start == .Auto else .Auto, start}) {
			settings := r.settings
			settings.trace_mode = mode
			testing.expect(t, renderer_apply_settings(r, settings), r.error)
			tracer: Pipeline_Rays = .Software if mode == .Software else .Hardware
			testing.expect_value(t, r.hardware_rt, tracer == .Hardware)
			tracer_made(t, r, tracer, only = false)
			tracer_frame_shadows(t, r, f.cube)
		}
		expect_clean(t, f.device)
	}
}

@(test)
a_device_without_ray_queries_starts_with_the_software_pipelines :: proc(t: ^testing.T) {
	if !SOFTWARE_TRACER {return}
	f: Cube_Fixture
	if !fixture_init(t, &f, 192, 128, tracer_settings(.Auto), hardware_rt = false) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	testing.expect(t, !r.hardware_rt)
	tracer_made(t, r, .Software, only = true)
	vertices, indices := cube_mesh()
	added: bool
	f.cube, added = mesh_add(r, vertices[:], indices[:])
	testing.expect(t, added)
	tracer_frame_shadows(t, r, f.cube)
	expect_clean(t, f.device)
}

// ---------------------------------------------------------------- moves

@(private = "file")
move_settings :: proc() -> Settings {
	s := test_settings()
	s.probe_grid, s.probe_cascades = 8, 2
	// The probe volume traces the probes what changed reaches, in an order
	// two renderers do not share: they do not give it byte for byte.
	s.gi_enabled = false
	return s
}

MOVE_TEST_SUN :: Sun_Desc{direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
MOVE_TEST_ENVIRONMENT :: Environment{sky = {0.3, 0.4, 0.6}}
MOVE_TEST_CAMERA :: Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

// A floor and a few boxes; the second one is skipped by the renderer: its mesh does not exist.
@(private = "file")
move_scene :: proc(cube: Mesh_Handle, instances: ^[5]Instance_Desc) {
	instances^ = {
		{object_id = 1, mesh = cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = cube, transform = trs({0, 5, 0}, {1, 1, 1}), hidden = true},
		{object_id = 3, mesh = cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
		{object_id = 4, mesh = cube, transform = trs({-3, 0.5, 1}, {1, 1, 1}), tint = {0.9, 0.2, 0.2}},
		{object_id = 5, mesh = cube, transform = trs({3, 0.5, -1}, {1, 1, 1}), tint = {0.2, 0.3, 0.9}},
	}
}

// An image is compared pixel by pixel with another: every pixel traces its
// own rays, those of the reference of the lights (the fixture has
// TEST_GENERATION).
@(private = "file")
move_frames :: proc(t: ^testing.T, r: ^Renderer, count: int) {
	for _ in 0 ..< count {testing.expect(t, reference_frame(r, {camera = MOVE_TEST_CAMERA}, {.Lights}, nil), r.error)}
}

@(test)
scene_move_leaves_the_scene_that_setting_it_again_would :: proc(t: ^testing.T) {
	moved, set: Cube_Fixture
	// The tree of the instances is kept for rays traced by software.
	settings := move_settings()
	settings.trace_mode = .Software
	if !cube_fixture_init(t, &moved, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&moved)
	if !cube_fixture_init(t, &set, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&set)
	instances: [5]Instance_Desc
	move_scene(moved.cube, &instances)
	lights := []Light_Desc{{position = {2, 3, 2}, color = {1, 0.9, 0.8}, intensity = 20 * math.PI, range = 9, indirect = 1, scattering = 1}}
	for f in ([]^Cube_Fixture{&moved, &set}) {
		scene_given(f.renderer, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		move_frames(t, f.renderer, 4)
	}
	r, expected := moved.renderer, set.renderer
	lights_before := len(r.scene.lights)

	// Wrong lists change nothing.
	testing.expect(t, !scene_move(r, {3}, {}))
	testing.expect(t, !scene_move(r, {5}, {trs({1, 1, 1}, {1, 1, 1})}))
	testing.expect(t, scene_move(r, {}, {}))
	// Instances that stay where they were move nothing.
	testing.expect(t, scene_move(r, {1, 3}, {instances[1].transform, instances[3].transform}))
	testing.expect(t, r.scene.touched_count == 0 && !r.scene.tlas_nodes_dirty)

	for step in 1 ..= 3 {
		instances[2].transform = trs({f32(step) * 0.7, 1.5, 0}, {2, 0.2, 2})
		instances[4].transform = trs({3, 0.5 + f32(step) * 0.4, -1}, {1, 1 + f32(step) * 0.2, 1})
		testing.expect(t, scene_move(r, {2, 4}, {instances[2].transform, instances[4].transform}))
		scene_given(expected, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		a, b := &r.scene, &expected.scene
		same := len(a.instances) == len(b.instances) && len(a.tlas_refs) == len(b.tlas_refs)
		testing.expect(t, same, "the tables are as long")
		if !same {return}
		for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "step %d: instance %d", step, i)}
		for item, i in a.tlas_items {testing.expectf(t, item == b.tlas_items[i], "step %d: item %d", step, i)}
		_, _, exact := tlas_exact(a, 0)
		testing.expectf(t, exact, "step %d: every node of the tree holds what is under it", step)
		testing.expect(t, a.tlas_nodes[0].bounds_min == b.tlas_nodes[0].bounds_min && a.tlas_nodes[0].bounds_max == b.tlas_nodes[0].bounds_max)
		for hw, i in a.hw_instances {testing.expectf(t, hw.transform == b.hw_instances[i].transform, "step %d: hardware instance %d", step, i)}
		testing.expect(t, a.bounds_min == b.bounds_min && a.bounds_max == b.bounds_max && a.has_bounds == b.has_bounds)
		testing.expect_value(t, len(a.lights), lights_before)
		testing.expect(t, !a.instances_dirty, "a move does not send the whole table")
		testing.expect_value(t, a.touched_count, 2)
		// The frame that follows draws the motion; the one after it, the instances at rest.
		move_frames(t, r, 1)
		move_frames(t, expected, 1)
		testing.expect_value(t, a.touched_count, 2)
		testing.expect(t, a.instances[2].prev_world == a.instances[2].world)
		move_frames(t, r, 1)
		move_frames(t, expected, 1)
		testing.expect_value(t, a.touched_count, 0)
		for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "step %d at rest: instance %d", step, i)}
	}
	move_frames(t, r, 4)
	move_frames(t, expected, 4)
	rhi.device_wait_idle(moved.device)
	rhi.device_wait_idle(set.device)
	pixels, w, h, ok := renderer_capture(r)
	other, _, _, other_ok := renderer_capture(expected)
	defer {delete(pixels); delete(other)}
	if !testing.expect(t, ok && other_ok, r.error) {return}
	differing := 0
	for value, i in pixels {
		if value != other[i] {differing += 1}
	}
	testing.expectf(t, differing == 0, "%d of %d bytes of the image differ from the scene set again", differing, len(pixels))
	// The slab is where it was moved to: it shades the floor under its new place.
	shadow := pixel(pixels, w, project(r, MOVE_TEST_CAMERA, {2.1, 0.001, -0.2}))
	lit := pixel(pixels, w, project(r, MOVE_TEST_CAMERA, {-1.5, 0.001, 2.5}))
	testing.expectf(t, lit[0] > shadow[0] + 30, "the floor under the moved slab %v is darker than the open floor %v (%dx%d)", shadow, lit, w, h)
	expect_clean(t, moved.device)
	expect_clean(t, set.device)
}

// A zero scale leaves nothing of an instance to draw nor an inverse to take
// rays into its mesh: with one the software tree walked the whole mesh for
// every ray that reached its box.
@(test)
an_instance_scaled_to_zero_is_drawn_and_traced_as_a_hidden_one :: proc(t: ^testing.T) {
	zero, hidden: Cube_Fixture
	settings := move_settings()
	settings.trace_mode = .Software
	if !cube_fixture_init(t, &zero, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&zero)
	if !cube_fixture_init(t, &hidden, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&hidden)
	instances: [5]Instance_Desc
	move_scene(zero.cube, &instances)
	lights := []Light_Desc{{position = {2, 3, 2}, color = {1, 0.9, 0.8}, intensity = 20 * math.PI, range = 9, indirect = 1, scattering = 1}}
	for f in ([]^Cube_Fixture{&zero, &hidden}) {
		scene_given(f.renderer, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		move_frames(t, f.renderer, 4)
	}
	r, expected := zero.renderer, hidden.renderer
	a, b := &r.scene, &expected.scene
	shown := instances[2].transform
	expect_same_image :: proc(t: ^testing.T, a, b: ^Cube_Fixture, what: string) {
		move_frames(t, a.renderer, 4)
		move_frames(t, b.renderer, 4)
		rhi.device_wait_idle(a.device)
		rhi.device_wait_idle(b.device)
		pixels, _, _, ok := renderer_capture(a.renderer)
		other, _, _, other_ok := renderer_capture(b.renderer)
		defer {delete(pixels); delete(other)}
		if !testing.expect(t, ok && other_ok, a.renderer.error) {return}
		differing := 0
		for value, i in pixels {if value != other[i] {differing += 1}}
		testing.expectf(t, differing == 0, "%s: %d of %d bytes of the image differ", what, differing, len(pixels))
	}
	expect_collapsed :: proc(t: ^testing.T, s: ^Scene_State, index: i32, what: string) {
		inst := s.instances[index]
		testing.expectf(t, inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED) == INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED, "%s: the instance is hidden by its transform", what)
		testing.expectf(t, inst.world_inv == {} && s.hw_instances[index].transform == {} && s.hw_instances[index].mask_flags & 0xff == 0, "%s: rays have no way into it", what)
		item := s.tlas_items[index]
		testing.expectf(t, item.min == item.max, "%s: its box %v is a point", what, item)
	}

	testing.expect(t, scene_move(r, {2}, {trs({0, 1.5, 0}, {0, 0, 0})}))
	instances[2].hidden = true
	scene_given(expected, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	expect_collapsed(t, a, 2, "moved to a zero scale")
	testing.expect_value(t, a.hidden_count, b.hidden_count)
	testing.expect(t, a.bounds_min == b.bounds_min && a.bounds_max == b.bounds_max)
	without_min, without_max := b.bounds_min, b.bounds_max
	testing.expect(t, len(a.translucent) == len(b.translucent) && len(a.writers) == len(b.writers) && a.overlay_count == b.overlay_count)
	expect_same_image(t, &zero, &hidden, "moved to a zero scale")

	// A move that gives it an inverse shows it again, as a set that shows it;
	// the images differ by the motion it grows with.
	testing.expect(t, scene_move(r, {2}, {shown}))
	instances[2].hidden = false
	scene_given(expected, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 2)
	move_frames(t, expected, 2)
	for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "moved back: instance %d", i)}
	for hw, i in a.hw_instances {testing.expectf(t, hw == b.hw_instances[i], "moved back: hardware instance %d", i)}
	testing.expect_value(t, a.hidden_count, b.hidden_count)
	testing.expect(t, len(a.translucent) == len(b.translucent) && len(a.writers) == len(b.writers) && a.overlay_count == b.overlay_count)

	// A set gives the same, and a transform that is not finite hides it too.
	instances[2].transform = trs({0, 1.5, 0}, {0, 0, 0})
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	expect_collapsed(t, a, 2, "set with a zero scale")
	instances[2].transform = trs({math.nan_f32(), 1.5, 0}, {1, 1, 1})
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	expect_collapsed(t, a, 2, "set with a position that is not a number")
	testing.expect(t, a.has_bounds && a.bounds_min == without_min && a.bounds_max == without_max)
	// One hidden by its description stays hidden whatever its transform.
	instances[2].transform = trs({0, 1.5, 0}, {0, 0, 0})
	instances[2].hidden = true
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	testing.expect(t, a.instances[2].meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED) == INSTANCE_FLAG_HIDDEN)
	testing.expect(t, scene_move(r, {2}, {shown}))
	testing.expect(t, a.instances[2].meta.w & INSTANCE_FLAG_HIDDEN != 0)
	testing.expect_value(t, a.hidden_count, 2)
	expect_clean(t, zero.device)
	expect_clean(t, hidden.device)
}

@(test)
scene_tint_leaves_the_scene_that_setting_it_again_would :: proc(t: ^testing.T) {
	tinted, set: Cube_Fixture
	if !cube_fixture_init(t, &tinted, 96, 64, move_settings(), programs = true) {return}
	defer fixture_destroy(&tinted)
	if !cube_fixture_init(t, &set, 96, 64, move_settings(), programs = true) {return}
	defer fixture_destroy(&set)
	instances: [5]Instance_Desc
	move_scene(tinted.cube, &instances)
	for f in ([]^Cube_Fixture{&tinted, &set}) {
		scene_given(f.renderer, instances[:], nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		move_frames(t, f.renderer, 4)
	}
	r, expected := tinted.renderer, set.renderer
	testing.expect(t, !scene_tint(r, {3}, {}, {}))
	testing.expect(t, !scene_tint(r, {9}, {{1, 1, 1}}, {{}}))
	// The same values touch nothing.
	testing.expect(t, scene_tint(r, {0, 1}, {instances[0].tint, instances[1].tint}, {instances[0].emission, instances[1].emission}))
	testing.expect_value(t, r.scene.touched_count, 0)

	instances[3].tint, instances[3].emission = {0.1, 0.9, 0.2}, {0, 3, 0}
	instances[4].emission = {2, 2, 6}
	nodes := len(r.scene.tlas_nodes)
	testing.expect(t, scene_tint(r, {3, 4}, {instances[3].tint, instances[4].tint}, {instances[3].emission, instances[4].emission}))
	scene_given(expected, instances[:], nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	a, b := &r.scene, &expected.scene
	for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "instance %d", i)}
	testing.expect(t, !a.instances_dirty && !a.tlas_nodes_dirty && (!a.tlas_dirty || !r.hardware_rt), "a tint sends its instances alone")
	testing.expect_value(t, a.touched_count, 2)
	testing.expect_value(t, len(a.tlas_nodes), nodes)
	move_frames(t, r, 1)
	testing.expect_value(t, a.touched_count, 0)
	move_frames(t, r, 5)
	move_frames(t, expected, 6)
	rhi.device_wait_idle(tinted.device)
	rhi.device_wait_idle(set.device)
	pixels, w, _, ok := renderer_capture(r)
	other, _, _, other_ok := renderer_capture(expected)
	defer {delete(pixels); delete(other)}
	if !testing.expect(t, ok && other_ok, r.error) {return}
	differing := 0
	for value, i in pixels {
		if value != other[i] {differing += 1}
	}
	testing.expectf(t, differing == 0, "%d of %d bytes of the image differ from the scene set again", differing, len(pixels))
	glow := pixel(pixels, w, project(r, MOVE_TEST_CAMERA, {-3, 1.001, 1}))
	testing.expectf(t, glow[1] > glow[0] + 40 && glow[1] > glow[2] + 40, "the box that was tinted glows green, got %v", glow)
	expect_clean(t, tinted.device)
	expect_clean(t, set.device)
}

// Every node holds exactly what is under it.
@(private = "file")
tlas_exact :: proc(s: ^Scene_State, node: int) -> (bmin, bmax: Vec3, ok: bool) {
	n := s.tlas_nodes[node]
	bmin, bmax = Vec3{1e30, 1e30, 1e30}, Vec3{-1e30, -1e30, -1e30}
	ok = true
	if n.count > 0 {
		for ref in s.tlas_refs[n.left_first:][:n.count] {
			item := s.tlas_items[ref]
			for axis in 0 ..< 3 {bmin[axis], bmax[axis] = min(bmin[axis], item.min[axis]), max(bmax[axis], item.max[axis])}
		}
	} else {
		for child in ([2]int{int(n.left_first), int(n.left_first) + 1}) {
			cmin, cmax, child_ok := tlas_exact(s, child)
			ok &&= child_ok
			for axis in 0 ..< 3 {bmin[axis], bmax[axis] = min(bmin[axis], cmin[axis]), max(bmax[axis], cmax[axis])}
		}
	}
	return bmin, bmax, ok && bmin == n.bounds_min && bmax == n.bounds_max
}

@(private = "file")
move_grid :: proc(cube: Mesh_Handle, count: int, allocator := context.allocator) -> []Instance_Desc {
	instances := make([]Instance_Desc, count, allocator)
	side := 1
	for side * side < count {side += 1}
	for &instance, i in instances {
		instance = {object_id = u64(i + 1), mesh = cube, transform = trs({(f32(i % side) - f32(side - 1) * 0.5) * 1.5, 0.5, (f32(i / side) - f32(side - 1) * 0.5) * 1.5}, {1, 1, 1}), tint = {0.7, 0.7, 0.7}}
	}
	return instances
}

@(test)
scene_move_refits_the_tree_of_a_large_scene_until_it_fits_badly :: proc(t: ^testing.T) {
	f: Cube_Fixture
	// The tree of the instances is kept for rays traced by software.
	settings := move_settings()
	settings.trace_mode = .Software
	if !cube_fixture_init(t, &f, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	s := &r.scene
	count := 900
	instances := move_grid(f.cube, count)
	defer delete(instances)
	scene_given(r, instances, nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 2)
	built := make([]Gpu_Bvh_Node, len(s.tlas_nodes))
	defer delete(built)
	copy(built, s.tlas_nodes[:])
	_, _, exact := tlas_exact(s, 0)
	testing.expect(t, exact, "the tree as it was built")

	// A cube moved a little: the tree keeps its shape and holds it where it is now.
	near := trs({0.3, 2.5, 0.2}, {1, 1, 1})
	testing.expect(t, scene_move(r, {7}, {near}))
	testing.expect(t, s.tlas_nodes_dirty && !s.tlas_refs_dirty && !s.instances_dirty)
	testing.expect_value(t, len(s.tlas_nodes), len(built))
	shape := true
	changed := 0
	for node, i in s.tlas_nodes {
		shape &&= node.left_first == built[i].left_first && node.count == built[i].count
		if node != built[i] {changed += 1}
	}
	testing.expect(t, shape, "a refit keeps the shape of the tree")
	testing.expect(t, changed > 0 && changed < 64, "only what holds the cube changed")
	_, _, exact = tlas_exact(s, 0)
	testing.expect(t, exact, "the refit tree")
	testing.expect(t, s.bounds_max.y >= 3 - 1e-4, "the bounds of the scene follow the move")
	move_frames(t, r, 3)
	testing.expect(t, !s.tlas_nodes_dirty && s.touched_count == 0)

	// Far away it would stretch every node above it: the tree is built again.
	far := trs({5000, 0.5, -4000}, {1, 1, 1})
	testing.expect(t, scene_move(r, {7}, {far}))
	testing.expect(t, s.tlas_refs_dirty, "a tree that fits too badly is built again")
	_, _, exact = tlas_exact(s, 0)
	testing.expect(t, exact, "the tree built again")
	move_frames(t, r, 3)

	// Many at once go as few do: alone, not with the whole table.
	many := make([]u32, 296)
	places := make([]Mat4, len(many))
	defer {delete(many); delete(places)}
	for &desc, i in many {
		desc = u32(20 + i)
		places[i] = instances[20 + i].transform
		places[i][1, 3] += 0.25
	}
	testing.expect(t, scene_move(r, many, places))
	testing.expect(t, !s.instances_dirty && s.touched_count == len(many))
	move_frames(t, r, 3)
	testing.expect(t, !s.instances_dirty && s.touched_count == 0)
	for inst in s.instances {testing.expect(t, inst.prev_world == inst.world)}
	_, _, exact = tlas_exact(s, 0)
	testing.expect(t, exact, "the tree after many moved")
	expect_clean(t, f.device)
}

@(test)
the_lights_given_alone_change_nothing_else :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, move_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	s := &r.scene
	instances: [5]Instance_Desc
	move_scene(f.cube, &instances)
	scene_given(r, instances[:], {{position = {2, 3, 2}, color = {1, 1, 1}, intensity = 20 * math.PI, range = 9, indirect = 1, scattering = 1}}, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 3)
	nodes := len(s.tlas_nodes)
	scene_lights_given(r, {{position = {2, 3, 2}, color = {1, 1, 1}, intensity = 5 * math.PI, range = 9, indirect = 1, scattering = 1}, {position = {-2, 3, 2}, color = {1, 0, 0}, intensity = 15 * math.PI, range = 9, indirect = 1, scattering = 1}, {position = {0, 1, 0}, intensity = 0 * math.PI, range = 9, indirect = 1, scattering = 1}}, {}, MOVE_TEST_ENVIRONMENT)
	testing.expect_value(t, len(s.lights), 2)
	testing.expect_value(t, len(s.light_tree), 3)
	testing.expect(t, s.lights_dirty && !s.instances_dirty && !s.tlas_nodes_dirty && !s.sun.enabled)
	testing.expect_value(t, len(s.instances), 5)
	testing.expect_value(t, len(s.tlas_nodes), nodes)
	move_frames(t, r, 2)
	testing.expect(t, !s.lights_dirty)
	expect_clean(t, f.device)
}

@(test)
a_light_that_changes_goes_alone_and_the_gpu_holds_the_lights_of_the_scene :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, move_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	s := &r.scene
	instances: [5]Instance_Desc
	move_scene(f.cube, &instances)
	lights := make([]Light_Desc, 300)
	defer delete(lights)
	for &light, i in lights {light = {position = {f32(i % 20) * 0.6 - 6, 1, f32(i / 20) * 0.6 - 4}, color = {1, 0.8, 0.6}, intensity = 10, range = 3, radius = 0.05, indirect = 1, scattering = 1}}
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 2)
	for i in 0 ..< 3 {
		lights[37 + i * 50].position.y += 0.4
		lights[37 + i * 50].intensity = 12
		scene_lights_given(r, lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		testing.expect(t, !s.lights_dirty && len(s.light_ranges) == 1 && len(s.light_node_ranges) > 0, "the light that changed goes alone, with the nodes above it")
		move_frames(t, r, 1)
	}
	rhi.device_wait_idle(f.device)
	gpu_lights := make([]Gpu_Light, len(s.lights))
	defer delete(gpu_lights)
	nodes := make([]Gpu_Light_Node, len(s.light_tree))
	defer delete(nodes)
	testing.expect(t, rhi.buffer_read_slice(f.device, s.light_buffer, 0, gpu_lights) && rhi.buffer_read_slice(f.device, s.light_tree_buffer, 0, nodes))
	testing.expect(t, mem.compare(mem.slice_to_bytes(gpu_lights), mem.slice_to_bytes(s.lights[:])) == 0, "the GPU holds the lights of the scene")
	testing.expect(t, mem.compare(mem.slice_to_bytes(nodes), mem.slice_to_bytes(s.light_tree[:])) == 0, "and their tree")
	expect_clean(t, f.device)
}

MOVE_BENCHMARK :: #config(RENDER_BENCHMARK, false)

// What one instance that moves costs the scene of the renderer, against
// setting the scene again, without the frame that uploads it.
@(test)
scene_benchmark_moves_one_instance_of_many :: proc(t: ^testing.T) {
	when !MOVE_BENCHMARK {return} else {
		f: Cube_Fixture
		if !cube_fixture_init(t, &f, 96, 64, move_settings()) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		for count in ([]int{100, 500, 2000, 20000}) {
			instances := move_grid(f.cube, count)
			defer delete(instances)
			scene_given(r, instances, nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
			set, move := time.Duration(max(i64)), time.Duration(max(i64))
			for round in 0 ..< 10 {
				instances[5].transform[1, 3] = 0.5 + f32(round) * 0.01
				start := time.tick_now()
				scene_given(r, instances, nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
				set = min(set, time.tick_since(start))
			}
			for round in 0 ..< 50 {
				instances[5].transform[1, 3] = 0.7 + f32(round) * 0.01
				start := time.tick_now()
				scene_move(r, {5}, {instances[5].transform})
				move = min(move, time.tick_since(start))
			}
			fmt.printfln("scene: %d instances; given whole %.2f ms, scene_move of one %.1f us", count, time.duration_milliseconds(set), time.duration_microseconds(move))
		}
	}
}

@(private = "file")
Stages_Seen :: struct {
	runs:          [Frame_Stage]int,
	decal_targets: Decal_Targets,
	width, height: u32,
	eye:           Vec4,
	vertices:      bool,
	nested:        u32,
	data:          int,
	image:         bool,
	lit_image:     bool,
	kept:          [4]bool, // of the texture with history, frame by frame
	flat_kept:     [4]bool, // of the one without history, which keeps what it holds
	textures:      bool,    // every texture asked for was bound
	refused:       bool,    // a description no compute shader writes was refused
	worlds:        [2]u64,  // of the Simulate pass, frame by frame
	made:          [2]bool, // the buffer of the world, frame by frame
	written:       bool,    // rows went into it
	sides:         [Glass_Side]int,
	opaque:        bool,    // an opaque pass began and ended
	pyramid:       bool,    // the opaque pass built the depth pyramid and bound it, with no previous one in the first frame; no other stage binds it
	counters:      bool,    // the counters of a name were bound
	effect:        Texture_Handle, // the texture of the effect view the Effect pass drew
	effect_size:   [2]u32,
	post:          bool,   // the Post pass read the image and wrote the next one
	blended:       bool,   // the Blended pass bound the image at the size of the targets of the view
	post_size:     [2]u32,
	mips:          bool,   // a texture with mips bound one of them and refused one past them
	distortion:    bool,   // the Blend pass began one into the distortion target
	effect_distortion: bool, // the Effect pass, which has no image to displace, was refused one
	light, flat, depth, chain: Render_Resource, // of resource_declare
}

// What an extension is given at each stage, with the shaders of the engine,
// which have nothing of extensions: no nested views, no constants, no stages.
@(test)
render_stages_run_once_a_frame_and_for_its_view :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.8, 0.8, 0.8}}}
	scene_given(r, instances, nil, {direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.3, 0.4, 0.6}})
	camera := Camera{position = {0, 2, 5}, forward = {0, -2, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	record :: proc(s: ^Stage_Pass, user: rawptr) {
		seen := cast(^Stages_Seen)user
		seen.runs[s.stage] += 1
		switch s.stage {
		case .Geometry:
			seen.vertices = pass_vertices_begin(s, "test vertices") && s.width == 0 && s.height == 0
		case .Mask:
			seen.width, seen.height, seen.eye = s.width, s.height, s.eye
			seen.nested = pass_nested_add(s, {to_world = 1, previous = 1})
			seen.data = len(pass_extension_data(s, "absent"))
			if pass_mask_begin(s, "test mask") {
				pass_scissor(s, {1, 1, 4, 4})
				pass_scissor(s, {})
				pass_end(s)
			}
		case .Decal:
			seen.decal_targets = pass_decal_targets(s)
			pass_decal_begin(s, "test decals")
			pass_end(s)
		case .Lit:
			seen.lit_image = pass_resource(s, 0, .Image)
			at := seen.runs[.Lit] - 1
			// The texture of the third frame is another size: it is made again and keeps nothing.
			kept_ok, kept := pass_texture_shape(s, {resource = seen.light, format = .RGBA16_Float, width = 4, height = 4, depth = 3 if at == 2 else 2, history = true})
			bound := pass_resource(s, 1, seen.light) && pass_resource(s, 2, seen.light, previous = true)
			flat_ok, flat_kept := pass_texture_shape(s, {resource = seen.flat, format = .R32_Float, width = 8, height = 2})
			refused, _ := pass_texture_shape(s, {resource = seen.depth, format = .D32_Float, width = 8, height = 2})
			seen.textures = (at == 0 || seen.textures) && kept_ok && bound && flat_ok && pass_resource(s, 3, seen.flat)
			seen.refused = !refused && !pass_resource(s, 4, seen.depth)
			if at < len(seen.kept) {seen.kept[at], seen.flat_kept[at] = kept, flat_kept}
		case .Simulate:
			at := seen.runs[.Simulate] - 1
			if at < len(seen.worlds) {seen.worlds[at] = s.world}
			// The second frame asks for it again: the renderer keeps it.
			ok, made := pass_buffer(s, 0, {name = "test state", size = 64})
			if at < len(seen.made) {seen.made[at] = ok && made}
			rows := [4]u32{1, 2, 3, 4}
			seen.written = pass_buffer_write(s, {name = "test state", size = 64}, 16, &rows, size_of(rows)) && pass_buffer_fill(s, {name = "test state", size = 64}, 0, 16, 0)
			seen.written &&= !pass_buffer_write(s, {name = "test state", size = 32}, 0, &rows, size_of(rows))
			seen.counters = pass_counters(s, 1, "test counters")
		case .Blend:
			seen.sides[s.glass] += 1
			pass_blend_begin(s, "test blend")
			pass_end(s)
			seen.distortion = pass_distortion_begin(s, "test distortion")
			if seen.distortion {pass_end(s)}
		case .Effect:
			seen.effect, seen.effect_size = s.texture, {s.width, s.height}
			pass_blend_begin(s, "test effect")
			pass_end(s)
			seen.effect_distortion = pass_distortion_begin(s, "test effect distortion")
			if seen.effect_distortion {pass_end(s)}
		case .Post:
			seen.post_size = {s.output_width, s.output_height}
			image := s.pass.shown
			seen.post = pass_resource(s, 0, .Image) && pass_resource(s, 1, .Image_Next) && s.pass.shown != image
			made, _ := pass_texture_shape(s, {resource = seen.chain, format = .RGBA16_Float, width = 8, height = 4, mips = RENDER_MIPS_ALL})
			seen.mips = made && pass_resource(s, 2, seen.chain, mip = 3) && !pass_resource(s, 3, seen.chain, mip = 4)
			_, pyramid := pass_depth_pyramid(s, 5)
			seen.pyramid &&= !pyramid && !pass_depth_pyramid_build(s)
		case .Blended:
			seen.blended = pass_resource(s, 0, .Image) && s.pass.shown == s.pass.t.display && s.width == s.pass.t.width
		case .Instances, .Custom:
		case .Inspect:
			seen.width, seen.height = s.width, s.height
			seen.image = pass_resource(s, 0, .Image)
		}
	}
	opaque :: proc(s: ^Stage_Pass, user: rawptr) {
		seen := (^Stages_Seen)(user)
		seen.opaque = pass_opaque_begin(s)
		if seen.opaque {pass_end(s)}
		_, before := pass_depth_pyramid(s, 1, previous = true)
		built := pass_depth_pyramid_build(s)
		levels, now := pass_depth_pyramid(s, 0)
		seen.pyramid = !before && built && now && levels == s.pass.t.hiz_levels
	}
	seen := Stages_Seen{light = resource_declare(r, "test light"), flat = resource_declare(r, "test flat"), depth = resource_declare(r, "test depth"), chain = resource_declare(r, "test chain")}
	lit := []Render_Use{{resource = .Image, access = .Write}, {resource = seen.light, access = .Write}, {resource = seen.light, previous = true}, {resource = seen.flat, access = .Write}, {resource = seen.depth, access = .Write}}
	post := []Render_Use{{resource = .Image}, {resource = .Image_Next, access = .Write}, {resource = seen.chain, access = .Write}}
	blended := []Render_Use{{resource = .Image, access = .Write}}
	testing.expect(t, frame_node(r, {stage = .Lit, name = "opaque", record = opaque, user = &seen,
		uses = {{resource = .Depth, access = .Write}, {resource = .Shadow_Atlas}}}), r.error)
	for stage in ([]Frame_Stage{.Geometry, .Simulate, .Decal, .Mask, .Lit, .Blend, .Blended, .Post, .Effect}) {
		uses := lit if stage == .Lit else post if stage == .Post else blended if stage == .Blended else nil
		if stage == .Mask {uses = {{resource = .Nested_Views, access = .Write}}}
		testing.expect(t, frame_node(r, {stage = stage, name = "test", uses = uses, record = record, user = &seen}), r.error)
	}
	testing.expect(t, !frame_node(r, {stage = .Mask}))
	testing.expect(t, !frame_node(r, {stage = .Custom, name = "record", record = record, user = &seen}), "a Custom pass goes in a render pipeline")
	testing.expect(t, !frame_node(r, {stage = .Inspect, name = "record", record = record, user = &seen}), "an Inspect pass goes in the inspection of a view")
	effect, made := ui_texture_add(r, 8, 4, "test effect", effects = true)
	testing.expect(t, made)
	// The passes are of the frame they were asked for.
	testing.expect(t, renderer_frame(r, {camera = camera, effect_views = {{texture = effect, camera = camera}}}), r.error)
	// Distortion keeps its targets for the frame after one that drew it, and no longer.
	distorting := [2]bool{r.main.targets.distortion != 0 && r.main.targets.scene_copy != 0, false}
	for i in 0 ..< 2 {
		testing.expect(t, frame_node(r, {stage = .Lit, name = "test", uses = lit, record = record, user = &seen}))
		if i == 0 {testing.expect(t, frame_node(r, {stage = .Simulate, name = "test", record = record, user = &seen}))}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		if i == 0 {distorting[1] = r.main.targets.distortion != 0}
	}
	testing.expect_value(t, distorting, [2]bool{true, true})
	testing.expect_value(t, [2]rhi.Texture{r.main.targets.distortion, r.main.targets.scene_copy}, [2]rhi.Texture{0, 0})
	testing.expect(t, seen.distortion && !seen.effect_distortion, "the Blend pass distorts; the Effect pass has no image to")
	rhi.device_wait_idle(f.device)
	expect_clean(t, f.device)
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, seen.runs, [Frame_Stage]int{.Geometry = 1, .Instances = 0, .Simulate = 2, .Decal = 1, .Mask = 1, .Lit = 3, .Blend = 1, .Blended = 1, .Post = 1, .Effect = 1, .Custom = 0, .Inspect = 0})
	testing.expect(t, seen.post && seen.blended && seen.mips)
	testing.expect_value(t, seen.decal_targets, Decal_Targets{.Color, .Normal, .Surface})
	testing.expect_value(t, seen.post_size, [2]u32{r.main.targets.output_width, r.main.targets.output_height})
	testing.expect_value(t, seen.effect, effect)
	testing.expect_value(t, seen.effect_size, [2]u32{8, 4})
	testing.expect(t, ui_texture_remove(r, effect))
	testing.expect(t, seen.lit_image && seen.textures && seen.refused)
	// The buffer of a world is made once and kept for it.
	testing.expect_value(t, seen.worlds, [2]u64{r.world_key, r.world_key})
	testing.expect_value(t, seen.made, [2]bool{true, false})
	testing.expect(t, seen.written && seen.opaque && seen.counters && seen.pyramid)
	testing.expect_value(t, seen.sides, [Glass_Side]int{.All = 1, .Behind = 0, .Front = 0})
	values, counted := renderer_counters(r, "test counters")
	testing.expect(t, counted && values == {})
	testing.expect(t, buffer_release(r, r.world_key, "test state"))
	testing.expect(t, !buffer_release(r, r.world_key, "test state"))
	// The texture with history keeps the frame before, until it is made again.
	testing.expect_value(t, seen.kept, [4]bool{false, true, false, false})
	// One without history is kept too while it keeps its size.
	testing.expect_value(t, seen.flat_kept, [4]bool{false, true, true, false})
	held := 0
	for entry in r.main.extension_textures {if entry.resource != .None {held += 1}}
	testing.expect_value(t, held, 2)
	testing.expect(t, seen.vertices)
	testing.expect_value(t, seen.width, r.main.targets.width)
	testing.expect_value(t, seen.height, r.main.targets.height)
	testing.expect_value(t, seen.eye, Vec4{0, 2, 5, 1})
	testing.expect_value(t, seen.nested, u32(0))
	testing.expect_value(t, seen.data, 0)
	// The pass of an inspection runs for the view that names it, in the frames that name it.
	seen.width, seen.height = 0, 0
	testing.expect(t, renderer_frame(r, {camera = camera, inspection = {record = record, user = &seen, uses = {0 = {resource = .Image}}, use_count = 1}}), r.error)
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, seen.runs[.Inspect], 1)
	testing.expect(t, seen.image && seen.width == r.main.targets.width && seen.height == r.main.targets.height)
	// A view that went a frame without asking for its textures has them no more; one that is inspected runs no Lit pass.
	testing.expect_value(t, seen.runs[.Lit], 3)
	for entry in r.main.extension_textures {testing.expect_value(t, entry.resource, Render_Resource.None)}
	for _ in 0 ..< 2 {
		testing.expect_value(t, stage_pipeline(r, {stage = .Decal, shader = "absent", targets = {.Color}, name = "absent"}), rhi.Pipeline(0))
		testing.expect_value(t, stage_pipeline(r, {stage = .Geometry, shader = "absent", name = "absent"}), rhi.Pipeline(0))
	}
	asked := 0
	for entry in r.stage_pipelines {if entry.asked {asked += 1}}
	testing.expect_value(t, asked, 2)
	expect_clean(t, f.device)
}


// The renderer draws relative to an origin that follows the eye: a scene
// 15 km from the centre of the world looks as it does at the centre, and the
// frame after the origin jumps goes on from the one before as any other does.
@(test)
render_far_from_the_centre_looks_as_at_it_and_a_jump_keeps_the_history :: proc(t: ^testing.T) {
	W :: 96
	H :: 64
	Image :: [W * H * 4]f16
	// On the heap: six images overflow the stack of a test.
	shown :: proc(t: ^testing.T, at: Vec3, jump: bool, offscreen := false) -> (image, next: ^Image, origin: Vec3) {
		image, next = new(Image), new(Image)
		f: Cube_Fixture
		settings := test_settings()
		settings.gi_enabled = false
		if !cube_fixture_init(t, &f, W, H, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs(at + {0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
			{object_id = 2, mesh = f.cube, transform = trs(at + {0, 0.5, 0}, {1, 1, 1}), tint = {0.9, 0.3, 0.2}},
		}
		lights := []Light_Desc{{position = at + {1.5, 2, 1}, color = {1, 0.9, 0.8}, intensity = 20, range = 10, indirect = 1, scattering = 1}}
		scene_given(r, instances, lights, {direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {use_background = true})
		camera := Camera{position = at + {0, 2, 5}, forward = {0, -2, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< 16 {testing.expect(t, renderer_frame(r, {camera = camera, offscreen = offscreen}), r.error)}
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, image[:])), rhi.device_error(f.device))
		origin = renderer_origin(r)
		// The eye stays within reach of where the origin jumps to.
		if jump {renderer_origin_set(r, origin + {-ORIGIN_STEP, 0, ORIGIN_STEP})}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, next[:])), rhi.device_error(f.device))
		expect_clean(t, f.device)
		return
	}
	difference :: proc(a, b: ^Image) -> (mean, most: f32) {
		for i in 0 ..< len(a) {
			if i % 4 == 3 {continue}
			d := abs(f32(a[i]) - f32(b[i]))
			mean += d
			most = max(most, d)
		}
		return mean / f32(W * H * 3), most
	}
	centre, centre_next, at_centre := shown(t, {}, false)
	far, jumped, at_far := shown(t, {15000, 0, -12000}, true)
	defer {free(centre); free(centre_next); free(far); free(jumped)}
	testing.expect_value(t, at_centre, Vec3{})
	testing.expect_value(t, at_far, Vec3{15360, 0, -12288})
	// The texels of the maps of the sun lie on the world: a scene elsewhere meets
	// them at another phase, and a pixel at the border of a shadow differs by a
	// tap of its filter (BORDER), no more.
	BORDER :: 0.12
	mean, most := difference(centre, far)
	testing.expectf(t, mean < 0.002 && most < BORDER, "15 km away the image is the one at the centre: mean %v, most %v", mean, most)
	still, still_most := difference(centre, centre_next)
	mean, most = difference(far, jumped)
	testing.expectf(t, mean <= still * 1.5 + 1e-4 && most <= still_most * 1.5 + 1e-3, "the frame after a jump goes on from the one before as any other: mean %v, most %v; without a jump %v, %v", mean, most, still, still_most)
	// An offscreen frame does not move the origin: 15 km from it, its view
	// projects from its eye and looks as one at the centre.
	away, away_next, at_away := shown(t, {15000, 0, -12000}, false, offscreen = true)
	defer {free(away); free(away_next)}
	testing.expect_value(t, at_away, Vec3{})
	mean, most = difference(centre, away)
	testing.expectf(t, mean < 0.002 && most < BORDER, "a view 15 km from the origin is the one at it: mean %v, most %v", mean, most)
}

// A highlight narrower than a pixel, jittered over the frames: the resolve
// weighs it by how bright it shows, not by the light scale of the scene. Under
// a key light a thousand times stronger that lights nothing in view, the same
// exposure shows the same highlight, and it changes as much from frame to frame.
@(test)
taa_weighs_the_light_as_it_shows :: proc(t: ^testing.T) {
	WIDTH :: 64
	ROW :: 24
	FIRST :: 24
	WIDE :: 16
	settings := DEFAULT_SETTINGS
	settings.gi_enabled = false
	camera := Camera{position = {0, 0, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	change, scale: [2]f32 // change: of the highlight from frame to frame, nits
	for dim, c in ([2]bool{false, true}) {
		f: Fixture
		if !fixture_init(t, &f, WIDTH, 48, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		vertices, indices := cube_mesh()
		mesh, _ := mesh_add(r, vertices[:], indices[:])
		stripe := Instance_Desc{object_id = 1, mesh = mesh, transform = linalg.matrix4_translate_f32({0.01, 0, 0}) * linalg.matrix4_scale_f32({0.05, 2, 0.05}), tint = {0, 0, 0}, emission = {50, 50, 50}}
		key := []Light_Desc{{position = {0, 0, -500}, color = {1, 1, 1}, intensity = 4096, range = 1, indirect = 1, scattering = 1}}
		testing.expect(t, scene_given(r, {stripe}, key if dim else nil, {}, {}))
		scale[c] = r.scene.light_scale
		pixels := make([]f16, WIDTH * 48 * 4, context.temp_allocator)
		before: [WIDE]f32
		for frame in 0 ..< 24 {
			if !testing.expect(t, fixture_frame(&f, {camera = camera}), r.error) {return}
			rhi.device_wait_idle(f.device)
			testing.expect(t, golden_read_texture(f.device, r.main.targets.taa[(r.main.frames - 1) % 2], mem.slice_data_cast([]u8, pixels)))
			for x in 0 ..< WIDE {
				v := f32(pixels[((ROW * WIDTH) + FIRST + x) * 4 + 1]) / scale[c]
				if frame > 0 {change[c] += abs(v - before[x])}
				before[x] = v
			}
		}
		expect_clean(t, f.device)
	}
	testing.expectf(t, scale[0] / scale[1] > 500, "the key light changes the light scale: %v", scale)
	testing.expectf(t, change[0] > 0 && abs(change[1] / change[0] - 1) < 0.05, "the highlight changes as much from frame to frame under either light scale: %v nits", change)
}

// Two triangles in one cluster, each wholly inside a different sun ring.
// The cluster crosses both. Each map should raster only its own triangle.
@(test)
render_sun_rings_exclude_triangles_already_inside_finer_levels :: proc(t: ^testing.T) {
	f: Fixture
	settings := test_settings()
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 192, 128, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	vertices: [6]Mesh_Vertex
	for center, k in ([2]f32{0, 6}) {
		for p, i in ([3]Vec3{{-0.5, 0, -0.5}, {0, 0, 0.5}, {0.5, 0, -0.5}}) {
			vertices[k * 3 + i] = {position = p + Vec3{center, 0, 0}, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, color = {1, 1, 1}}
		}
	}
	mesh, ok := mesh_add(r, vertices[:], {0, 1, 2, 3, 4, 5})
	if !testing.expect(t, ok, r.error) {return}
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}
	if !testing.expect(t, scene_given(r, {{object_id = 1, mesh = mesh, transform = trs({}, {1, 1, 1}), tint = {1, 1, 1}}}, nil, sun, {}), r.error) {return}
	camera := Camera{position = {0, 12, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 64, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}}
	_, rows := shadow_stats(t, r)
	for row, i in rows[:2] {
		triangles: u32
		for count in row.rastered {triangles += count}
		testing.expectf(t, row.clusters == 1 && triangles == 1, "sun level %d: %v", i, row)
	}
	expect_clean(t, f.device)
}
