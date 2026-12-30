package mirai_render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import "mirai:rhi"

// A tube of 10 flat sides and smooth normals, as the arm of a character.
@(private = "file")
tube :: proc(t: ^testing.T, r: ^Renderer, sides := 10) -> (mesh: Mesh_Handle, influences: []Skin_Influence, ok: bool) {
	vertices := make([]Mesh_Vertex, (sides + 1) * 2, context.temp_allocator)
	given := make([]Skin_Influence, len(vertices), context.temp_allocator)
	indices := make([dynamic]u32, 0, sides * 6, context.temp_allocator)
	for &v, i in vertices {
		angle := (f32(i / 2) + 0.5) * 2 * math.PI / f32(sides)
		n := Vec3{0, math.sin(angle), math.cos(angle)}
		v = {position = n * 0.5 + {f32(i % 2) * 3 - 1.5, 0, 0}, normal = n, tangent = {1, 0, 0, 1}, color = {1, 1, 1}, material = 1}
		given[i] = test_two_joints(f32(i % 2))
	}
	for side in u32(0) ..< u32(sides) {
		a := side * 2
		append(&indices, a, a + 1, a + 2, a + 2, a + 1, a + 3)
	}
	// Outward faces counter-clockwise.
	a, b, c := vertices[indices[0]], vertices[indices[1]], vertices[indices[2]]
	e, g := b.position - a.position, c.position - a.position
	face := Vec3{e.y * g.z - e.z * g.y, e.z * g.x - e.x * g.z, e.x * g.y - e.y * g.x}
	if face.x * a.normal.x + face.y * a.normal.y + face.z * a.normal.z < 0 {
		for i := 0; i < len(indices); i += 3 {slice.swap(indices[:], i + 1, i + 2)}
	}
	origins: []u32
	mesh, origins, ok = test_mesh_add(r, vertices, indices[:])
	return mesh, test_by_cluster(origins, given), ok && testing.expect(t, ok, r.error)
}

// The light of the points (contact.comp, direct_samples.comp) follows the smooth
// normal of a mesh, not the plane of each triangle, whatever draws the mesh: no
// step where two sides meet. A lamp behind a wall takes its share of the light
// of the pair by that normal too.
@(test)
the_light_of_the_points_is_smooth_over_the_sides_of_a_mesh :: proc(t: ^testing.T) {
	SIZE :: 256
	settings := DEFAULT_SETTINGS
	settings.taa, settings.detail_rays, settings.direct_samples = false, false, 7
	settings.probe_grid, settings.probe_cascades = 12, 2
	f: Fixture
	if !fixture_init(t, &f, SIZE, SIZE, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	mesh, influences, ok := tube(t, r)
	if !ok {return}
	white := DEFAULT_MATERIAL
	white.base_color, white.roughness = {0.8, 0.8, 0.8}, 0.9
	if !testing.expect(t, materials_set(r, {white}), r.error) {return}
	pose, posed := skin_create(r, mesh, influences, 2)
	if !testing.expect(t, posed && skin_update(r, pose, {1, 1}, true), r.error) {return}
	camera := Camera{position = {0, 0, 1.6}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE, own = 1}
	wall := Instance_Desc{object_id = 2, mesh = mesh, transform = 1, tint = {1, 1, 1}}
	wall.transform[0, 0], wall.transform[1, 1], wall.transform[2, 2] = 3, 0.1, 3
	wall.transform[1, 3], wall.transform[2, 3] = -2, 1
	lamp := Light_Desc{position = {0, 3, 1}, color = {1, 1, 1}, intensity = 40, range = 20, radius = 0.05}
	hidden, across := lamp, lamp
	hidden.position = {0, -3, 2}
	// The side that faces the camera turns away from this one, its upper normals do not.
	across.position = {0, 3, 0.2}
	Case :: struct {mode: Debug_View, lights: []Light_Desc, contact, half: bool}
	cases := [?]Case{
		{.Indirect, nil, true, true}, {.Indirect, nil, true, false}, {.Indirect, nil, false, true},
		{.Direct, {across}, true, true}, {.Direct, {lamp, hidden}, true, true}, {.Direct, {lamp, hidden}, true, false},
	}
	for kind in ([]enum {Static, Skinned, Viewmodel}{.Static, .Skinned, .Viewmodel}) {
		arm := Instance_Desc{object_id = 1, mesh = mesh, transform = 1, tint = {1, 1, 1}}
		if kind != .Static {arm.pose = pose}
		if kind == .Viewmodel {arm.owner, arm.viewmodel = 1, true}
		for c in cases {
			settings.contact_occlusion, settings.direct_half_resolution = c.contact, c.half
			if !testing.expect(t, renderer_apply_settings(r, settings), r.error) {return}
			if !testing.expect(t, scene_given(r, {arm, wall}, c.lights, {}, {sky = {1, 1, 1}}), r.error) {return}
			for _ in 0 ..< 30 {if !testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = c.mode}}), r.error) {return}}
			pixels := make([][4]f16, SIZE * SIZE, context.temp_allocator)
			if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(pixels))) {return}
			// Down the arm, off its silhouettes: the sides meet at rows 89 and 166.
			low, high, step := max(f32), min(f32), f32(0)
			for y in 50 ..< 205 {
				v, next := f32(pixels[y * SIZE + SIZE / 2].x), f32(pixels[(y + 1) * SIZE + SIZE / 2].x)
				low, high, step = min(low, v), max(high, v), max(step, abs(next - v))
			}
			testing.expectf(t, high > low && step < 0.08 * (high - low), "%v %v, %d lamps, contact %v, half %v: a step of %.3f in a range of %.3f", kind, c.mode, len(c.lights), c.contact, c.half, step, high - low)
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Nothing stands between this lamp and the tube, whose side that faces the
// camera turns away from it by less than its normals do: the rays that would
// leave that side through the tube itself hide none of its light, and end at the
// lamp, not at the plate beside it. The sides are wide, or the bias of a ray
// would clear them.
@(test)
a_lamp_the_normals_see_from_under_a_side_is_not_hidden_by_it :: proc(t: ^testing.T) {
	SIZE :: 256
	settings := DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	f: Fixture
	if !fixture_init(t, &f, SIZE, SIZE, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	mesh, _, ok := tube(t, r)
	if !ok || !testing.expect(t, materials_set(r, {DEFAULT_MATERIAL}), r.error) {return}
	arm := Instance_Desc{object_id = 1, mesh = mesh, transform = 1, tint = {1, 1, 1}}
	arm.transform[0, 0], arm.transform[1, 1], arm.transform[2, 2] = 4, 4, 4
	camera := Camera{position = {0, 0, 6.4}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for behind in ([]f32{5, 10, 14}) {
		z := 1.9 - 12 * math.tan(behind * math.RAD_PER_DEG)
		lamp := Light_Desc{position = {0, 12, z}, color = {1, 1, 1}, intensity = 640, range = 80, radius = 0.05}
		plate := Instance_Desc{object_id = 2, mesh = mesh, transform = 1, tint = {1, 1, 1}}
		plate.transform[1, 1], plate.transform[1, 3], plate.transform[2, 3] = 0.01, 11.9, z + 0.56
		light: [2][SIZE]f32
		for &column, shadowless in light {
			lamp.shadowless = shadowless == 1
			if !testing.expect(t, scene_given(r, {arm, plate}, {lamp}, {}, {}), r.error) {return}
			for _ in 0 ..< 4 {if !testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Direct}}), r.error) {return}}
			pixels := make([][4]f16, SIZE * SIZE, context.temp_allocator)
			if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(pixels))) {return}
			for &v, y in column {v = f32(pixels[y * SIZE + SIZE / 2].x)}
		}
		// The side that faces the camera spans rows 90 to 166.
		most, apart := f32(0), f32(0)
		for y in 90 ..< 166 {
			most = max(most, light[1][y])
			apart = max(apart, abs(light[0][y] - light[1][y]))
		}
		testing.expectf(t, most > 0 && apart < 0.05 * most, "%v degrees behind: %.5f of %.5f of its light is lost", behind, apart, most)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The bent normal of a point leans from its smooth normal as it does from its
// plane (contact.comp): a turn keeps its length and its angle, also where a sum
// of the three would vanish, 60 degrees apart, or fall under the surface.
@(test)
a_direction_turns_with_the_normal_it_leans_from :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 16, 16) {return}
	defer fixture_destroy(&f)
	d := f.device
	COUNT :: 64
	values: [COUNT * 4]Vec4
	unit :: proc(angle, around: f32) -> Vec3 {
		return {math.sin(angle) * math.cos(around), math.sin(angle) * math.sin(around), math.cos(angle)}
	}
	for i in 0 ..< COUNT {
		// The plane is z. The normal is up to 87 degrees off it, the direction to the other side.
		to, v := unit(f32(i % 8) * 0.2 + 0.1, 0.7), unit(f32(i / 8) * 0.2, 0.7 + math.PI)
		if i == 0 {to, v = unit(math.PI / 3, 0), unit(math.PI / 3, math.PI)}
		values[i * 4], values[i * 4 + 1], values[i * 4 + 2] = {v.x, v.y, v.z, 0}, {0, 0, 1, 0}, {to.x, to.y, to.z, 0}
	}
	buffer := rhi.buffer_create(d, {size = size_of(values), usage = {.Storage}, memory = .GPU, name = "turns"})
	pipeline := rhi.pipeline_create_compute(d, {shader = rhi.test_shader("turn.comp"), name = "turns"})
	defer rhi.buffer_destroy(d, buffer)
	defer rhi.pipeline_destroy(d, pipeline)
	if !testing.expect(t, buffer != 0 && pipeline != 0 && rhi.buffer_upload_slice(d, buffer, 0, values[:]), rhi.device_error(d)) {return}
	cmd, ok := rhi.frame_begin(d)
	if !testing.expect(t, ok, rhi.device_error(d)) {return}
	rhi.cmd_bind_pipeline(cmd, pipeline)
	rhi.cmd_bind_buffer(cmd, 0, buffer)
	rhi.cmd_dispatch(cmd, 1)
	testing.expect(t, rhi.frame_end(d, cmd), rhi.device_error(d))
	rhi.device_wait_idle(d)
	if !testing.expect(t, rhi.buffer_read_slice(d, buffer, 0, values[:]), rhi.device_error(d)) {return}
	for i in 0 ..< COUNT {
		v, to, turned := values[i * 4], values[i * 4 + 2], values[i * 4 + 3]
		length := math.sqrt(turned.x * turned.x + turned.y * turned.y + turned.z * turned.z)
		leans := turned.x * to.x + turned.y * to.y + turned.z * to.z
		testing.expectf(t, abs(length - 1) < 1e-4 && abs(leans - v.z) < 1e-4, "%v from z to %v: %v, of length %v, leans %v and not %v", v, to, turned, length, leans, v.z)
	}
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation: %s", rhi.device_validation_message(d))
}

// What an opening shows is lit as the camera itself would see it from there, so
// that nothing changes as an eye goes through, and what is around the opening
// stays as it was: the pixels of each camera take the smooth normals and the
// roughness of its own triangles (vis_geometry_id) and the maps of the sun
// around its own eye (nested_maps). The opening here leads to where it is.
@(test)
a_nested_view_is_lit_as_the_view_it_stands_for :: proc(t: ^testing.T) {
	WIDTH, HEIGHT :: 256, 192
	settings := DEFAULT_SETTINGS
	settings.taa, settings.detail_rays, settings.direct_samples = false, false, 7
	settings.probe_grid, settings.probe_cascades = 12, 2
	f: Fixture
	if !fixture_init(t, &f, WIDTH, HEIGHT, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	mesh, _, ok := tube(t, r)
	if !ok {return}
	metal := DEFAULT_MATERIAL
	metal.base_color, metal.metallic, metal.roughness = {0.8, 0.8, 0.8}, 1, 0.15
	if !testing.expect(t, materials_set(r, {metal}), r.error) {return}
	arm, wall := Instance_Desc{object_id = 1, mesh = mesh, transform = 1, tint = {1, 1, 1}}, Instance_Desc{object_id = 2, mesh = mesh, transform = 1, tint = {1, 1, 1}}
	wall.transform[0, 0], wall.transform[1, 1], wall.transform[2, 2] = 3, 0.1, 3
	wall.transform[1, 3], wall.transform[2, 3] = -2, 1
	lamps := []Light_Desc{
		{position = {0, 3, 1}, color = {1, 1, 1}, intensity = 40, range = 20, radius = 0.05},
		{position = {0, -3, 2}, color = {1, 1, 1}, intensity = 40, range = 20, radius = 0.05},
	}
	camera := Camera{position = {0, 0, 1.6}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	Case :: struct {mode: Debug_View, lamps: []Light_Desc, sun: Sun_Desc}
	sun := Sun_Desc{enabled = true, direction = linalg.normalize(Vec3{0.3, 1, 0.5}), color = {1, 1, 1}, illuminance = 10}
	for c in ([]Case{{.Lighting, lamps, {}}, {.Direct, lamps, {}}, {.Direct, nil, sun}, {.Lighting, nil, sun}}) {
		mode := c.mode
		if !testing.expect(t, scene_given(r, {arm, wall}, c.lamps, c.sun, {sky = {1, 1, 1}}), r.error) {return}
		// The probes settle first and hold still in the two views compared.
		for _ in 0 ..< 30 {if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}}
		images: [2][][4]f16
		shift := 0
		for &pixels, opened in images {
			for _ in 0 ..< 3 {
				if opened == 1 && !testing.expect(t, nested_right_half(r, &shift), r.error) {return}
				if !testing.expect(t, renderer_frame(r, {camera = camera, offscreen = true, inspection = {mode = mode}}), r.error) {return}
			}
			pixels = make([][4]f16, WIDTH * HEIGHT, context.temp_allocator)
			if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(pixels))) {return}
		}
		depth := make([]f32, WIDTH * HEIGHT, context.temp_allocator)
		if !testing.expect(t, opaque_depth_read(f.device, &r.main.targets, depth)) {return}
		seen, apart, nested, nested_apart := 0, 0, 0, 0
		for y in 0 ..< HEIGHT {for x in 0 ..< WIDTH {
			i := y * WIDTH + x
			// The points and the filter reach a few pixels over the border of the opening.
			if depth[i] == 0 || abs(x - WIDTH / 2) <= 16 {continue}
			through := depth[i] < 0
			if through {nested += 1} else {seen += 1}
			for channel in 0 ..< 3 {
				a, b := f32(images[0][i][channel]), f32(images[1][i][channel])
				if abs(a - b) > 0.01 * max(a, b, 0.01) {
					if through {nested_apart += 1} else {apart += 1}
					break
				}
			}
		}}
		testing.expectf(t, nested > 1000 && seen > 1000, "%v, sun %v: %d pixels of the opening, %d of the view", mode, c.sun.enabled, nested, seen)
		testing.expectf(t, apart == 0, "%v, sun %v: %d of %d pixels of the view are lit otherwise with an opening on screen", mode, c.sun.enabled, apart, seen)
		testing.expectf(t, nested_apart == 0, "%v, sun %v: %d of %d pixels are lit otherwise through the opening", mode, c.sun.enabled, nested_apart, nested)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The light that reaches the points of a wall comes to its pixels the same
// whatever its normal map and its vertices say, also along the wall: the filter
// and the pixels take the points on its surface, whose plane is not that of its
// normals.
@(test)
the_normals_of_a_wall_leave_the_shadow_on_it_as_it_is :: proc(t: ^testing.T) {
	SIZE, TEXELS :: 192, 64
	settings := DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	settings.direct_samples, settings.direct_half_resolution = 7, true
	f: Fixture
	if !fixture_init(t, &f, SIZE, SIZE, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pixels: [TEXELS * TEXELS * 4]u8
	for i in 0 ..< TEXELS * TEXELS {
		tilt := f32(0.6) if (i / 4 + i / TEXELS / 4) % 2 == 0 else -0.6
		pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = u8((tilt * 0.5 + 0.5) * 255), 128, 230, 255
	}
	bumps, added := texture_add(r, {pixels = pixels[:], width = TEXELS, height = TEXELS, name = "bumps"})
	plain, bumpy := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	bumpy.textures[.Normal] = bumps
	if !testing.expect(t, added && materials_set(r, {plain, bumpy}), r.error) {return}
	corners, bent: [4]Mesh_Vertex
	for &v, i in corners {
		x, y := f32(i % 2), f32(i / 2)
		v = {position = {x * 8 - 4, y * 4 - 2, 0}, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, uv = {x * 8, y * 4}, uv1 = {x, y}, color = {1, 1, 1}, material = 1}
	}
	bent = corners
	for &v in bent {v.normal = {-0.342, 0, 0.94}}
	quad, made := mesh_add(r, corners[:], {0, 1, 2, 1, 3, 2})
	tilted, made_tilted := mesh_add(r, bent[:], {0, 1, 2, 1, 3, 2})
	if !testing.expect(t, made && made_tilted, r.error) {return}
	wall := Instance_Desc{object_id = 1, mesh = quad, transform = 1, tint = {1, 1, 1}}
	board := Instance_Desc{object_id = 2, mesh = quad, transform = 1, tint = {1, 1, 1}}
	board.transform[0, 0], board.transform[1, 1], board.transform[1, 3], board.transform[2, 3] = 0.5, 0.05, 0.3, 0.6
	lamp := Light_Desc{position = {0, 0.8, 3}, color = {1, 1, 1}, intensity = 100, range = 20, radius = 0.2}
	// Along the wall, a degree off it.
	camera := Camera{position = {-3.6, 0, 0.1}, forward = {1, 0, -0.02}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 50, exposure = UNIT_EXPOSURE}
	Wall :: enum {Plain, Bumpy, Tilted}
	seen: [Wall][][4]f16
	for &image, kind in seen {
		wall.material, wall.mesh = 2 if kind == .Bumpy else 1, tilted if kind == .Tilted else quad
		if !testing.expect(t, scene_given(r, {wall, board}, {lamp}, {}, {}), r.error) {return}
		for _ in 0 ..< 4 {if !testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Shadows}}), r.error) {return}}
		image = make([][4]f16, SIZE * SIZE, context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(image))) {return}
	}
	for kind in ([]Wall{.Bumpy, .Tilted}) {
		soft, apart := 0, 0
		most: f32
		for p, i in seen[.Plain] {
			if v := f32(p.x); v > 0.05 && v < 0.95 {soft += 1}
			d := abs(f32(p.x) - f32(seen[kind][i].x))
			// The filter weighs the points by their light, which their normals do say.
			if d > 0.05 {apart += 1}
			most = max(most, d)
		}
		testing.expectf(t, soft > 200 && apart == 0, "%v: %d pixels of the shadow differ, by up to %.3f, of %d in its penumbra", kind, apart, most, soft)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Around something round and thin, probes go behind the plane of one point after
// another: each fades out before, and leaves no line where it does.
@(test)
the_light_around_a_pole_has_no_line :: proc(t: ^testing.T) {
	SIZE :: 256
	settings := DEFAULT_SETTINGS
	settings.taa, settings.detail_rays, settings.contact_occlusion = false, false, false
	settings.probe_grid, settings.probe_cascades = 16, 2
	f: Fixture
	if !fixture_init(t, &f, SIZE, SIZE, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pole, _, ok := tube(t, r, 96)
	if !ok || !testing.expect(t, materials_set(r, {DEFAULT_MATERIAL}), r.error) {return}
	lying := Instance_Desc{object_id = 1, mesh = pole, transform = 1, tint = {1, 1, 1}}
	lying.transform[1, 1], lying.transform[2, 2] = 0.1, 0.1
	// A bright bar above it and a dim one below.
	above, below := lying, lying
	above.object_id, above.transform[1, 3], above.emission = 2, 1.3, {4, 4, 4}
	below.object_id, below.transform[1, 3], below.emission = 3, -1.3, {0.4, 0.4, 0.4}
	worst: f32
	for height in ([]f32{0, 0.15, 0.3, 0.45}) {
		lying.transform[1, 3] = height
		camera := Camera{position = {0.1, height, 0.25}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 28, near = 0.02, far = 50, exposure = UNIT_EXPOSURE}
		if !testing.expect(t, scene_given(r, {lying, above, below}, nil, {}, {sky = {0.05, 0.05, 0.05}}), r.error) {return}
		for _ in 0 ..< 60 {if !testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Indirect}}), r.error) {return}}
		pixels := make([][4]f16, SIZE * SIZE, context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(pixels))) {return}
		low, high, step := max(f32), min(f32), f32(0)
		for y in 40 ..< 215 {
			v, next := f32(pixels[y * SIZE + SIZE / 2].x), f32(pixels[(y + 1) * SIZE + SIZE / 2].x)
			low, high, step = min(low, v), max(high, v), max(step, abs(next - v))
		}
		worst = max(worst, step / max(high, 1e-6))
	}
	testing.expectf(t, worst > 0 && worst < 0.05, "a step of %.3f of the light", worst)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
