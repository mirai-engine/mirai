package mirai_render

import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

@(private = "file")
decal_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	s.gi_enabled = false
	s.taa = false
	return s
}

// A unit square facing +Y, u along +X and v along +Z, tangent along +X.
@(private = "file")
decal_quad :: proc(r: ^Renderer) -> Mesh_Handle {
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	mesh, _ := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	return mesh
}

@(private = "file")
decal_placed :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
decal_material :: proc(color: Vec3, opacity: f32, writes: asset.Decal_Writes, order: i32 = 0) -> Material_Desc {
	m := DEFAULT_MATERIAL
	m.alpha_mode, m.base_color, m.opacity, m.decal = .Decal, color, opacity, {writes = writes, order = order}
	return m
}

@(private = "file")
decal_pixel :: proc(r: ^Renderer, camera: Camera, world: Vec3) -> [2]int {
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{world.x, world.y, world.z, 1}
	ndc := clip.xy / clip.w
	return {int((ndc.x * 0.5 + 0.5) * f32(r.targets.width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.height))}
}

// The visibility pass where a point of the world shows after two frames: its base
// color (sRGB bytes) with metallic, and its shading normal with roughness.
@(private = "file")
Decal_Seen :: struct {
	albedo: [4]int,
	normal: Vec4,
}

@(private = "file")
decal_seen :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> (seen: Decal_Seen) {
	testing.expect(t, fixture_frame(f, {camera = camera}), f.renderer.error)
	seen.albedo = read_albedo(t, f, camera, world)
	seen.normal = read_normal(t, f, camera, world)
	return
}

// The lit image in linear light where a point of the world shows.
@(private = "file")
decal_lit :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> Vec3 {
	r := f.renderer
	for _ in 0 ..< 3 {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	p := decal_pixel(r, camera, world)
	i := (p.y * int(r.targets.width) + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

@(private = "file")
DECAL_ABOVE :: Camera{position = {0, 3, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

@(private)
srgb_byte :: proc(linear: f32) -> int {
	c := clamp(linear, 0, 1)
	s := c * 12.92 if c <= 0.0031308 else 1.055 * math.pow(c, 1 / 2.4) - 0.055
	return int(math.round(s * 255))
}

// The first visible decal requests its passes together, without stalling the frame.
@(test)
decal_passes_are_requested_together :: proc(t: ^testing.T) {
	under := Vec3{0.1, 0, 0.1}
	given :: proc(t: ^testing.T, f: ^Fixture) {
		r := f.renderer
		floor := DEFAULT_MATERIAL
		floor.base_color, floor.roughness = {0.5, 0.5, 0.5}, 0.8
		materials_set(r, {floor, decal_material({1, 0, 0}, 1, {.Color})})
		quad := decal_quad(r)
		ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
		top := Instance_Desc{object_id = 2, mesh = quad, transform = decal_placed({}, {1, 1, 1}), material = 2, tint = 1}
		testing.expect(t, scene_given(r, {ground, top}, nil, {}, {}), r.error)
	}
	whole: Fixture
	if !fixture_init(t, &whole, 96, 64, decal_settings()) {return}
	given(t, &whole)
	want := decal_seen(t, &whole, DECAL_ABOVE, under)
	fixture_destroy(&whole)

	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings(), desc = {later = {.Previews, .Debug, .Glass, .Decals}, pipeline_thread = true}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pipeline_threads_hold(r, true)
	before := renderer_pipelines_asked(r)
	given(t, &f)
	bare := decal_seen(t, &f, DECAL_ABOVE, under)
	testing.expectf(t, .Decals in r.features_making && bare.albedo != want.albedo, "while the threads make the decals the surface shows without one: %v", bare.albedo)
	records := make([]Pipeline_Record, PIPELINE_RECORDS, context.temp_allocator)
	count, _ := renderer_pipeline_records(r, before, renderer_pipelines_asked(r), records)
	decals, resolves := 0, 0
	for &record in records[:count] {
		if !record.featured || record.feature != .Decals {continue}
		decals += 1
		resolves += int(strings.contains(pipeline_record_name(&record), "resolve"))
		testing.expectf(t, record.asker == .Feature && record.needed != {} && record.waited == {}, "%s was asked by %v; a frame went without it %v, waited for it %v", pipeline_record_name(&record), record.asker, record.needed != {}, record.waited != {})
	}
	testing.expectf(t, resolves == 0 && decals > 0, "the first frame with a decal asked for %d pipelines of the decals, %d of them of the resolve that applies them", decals, resolves)
	testing.expectf(t, renderer_pipelines_pending(r) == decals, "the frames are short of %d pipelines, of the %d of the decals", renderer_pipelines_pending(r), decals)

	pipeline_threads_hold(r, false)
	renderer_pipelines_wait(r)
	asked, late := renderer_pipelines_asked(r), renderer_pipelines_late(r)
	testing.expect(t, fixture_frame(&f, {camera = DECAL_ABOVE}), r.error)
	testing.expectf(t, .Decals in r.features_ready && renderer_pipelines_pending(r) == 0, "the first frame with all of them in place is short of %d pipelines", renderer_pipelines_pending(r))
	got := decal_seen(t, &f, DECAL_ABOVE, under)
	testing.expectf(t, got == want, "and draws the decal as a renderer that started with all: %v, not %v", got, want)
	testing.expectf(t, renderer_pipelines_pending(r) == 0 && renderer_pipelines_late(r) == late, "the frames after it are short of %d pipelines, %d late", renderer_pipelines_pending(r), renderer_pipelines_late(r) - late)
	count, _ = renderer_pipeline_records(r, asked, renderer_pipelines_asked(r), records)
	for &record in records[:count] {
		testing.expectf(t, record.needed == {} && record.waited == {}, "%s, asked for after the decals were in place, is one a frame went without", pipeline_record_name(&record))
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A decal changes the surface under it before it is lit, exactly where it
// lies on it: only what its material writes, by its coverage. It is in no
// target of the visibility pass of its own, and the view has the decal targets only
// while the scene has a decal.
@(test)
a_decal_changes_only_what_it_writes_of_the_surface_under_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// 30 degrees towards +X of the image.
	tilt := [4]u8{191, 128, 238, 255}
	tilted, made := texture_add(r, {pixels = tilt[:], width = 1, height = 1, normal_map = true, name = "decal tilt"})
	testing.expect(t, made, r.error)
	floor := DEFAULT_MATERIAL
	floor.base_color, floor.roughness = {0.5, 0.5, 0.5}, 0.8
	paint := decal_material({1, 0, 0}, 1, {.Color})
	rebar := decal_material({0, 0, 1}, 1, {.Normal})
	rebar.textures[.Normal] = tilted
	wet := decal_material({0, 1, 0}, 1, {.Surface})
	wet.roughness, wet.metallic = 0.2, 1
	half := decal_material({1, 0, 0}, 0.5, {.Color})
	materials_set(r, {floor, paint, rebar, wet, half})
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	under, beside := Vec3{0.1, 0, 0.1}, Vec3{1.2, 0, 0}
	scene_given(r, {ground}, nil, {}, {})
	bare := decal_seen(t, &f, DECAL_ABOVE, under)
	testing.expect(t, len(r.scene.decals) == 0 && decal_memory(r) == 0, "without a decal the view holds no memory for decals")

	for decal, i in ([4]Material_Handle{2, 3, 4, 5}) {
		top := Instance_Desc{object_id = 2, mesh = quad, transform = decal_placed({}, {1, 1, 1}), material = decal, tint = 1}
		testing.expect(t, scene_given(r, {ground, top}, nil, {}, {}), r.error)
		seen := decal_seen(t, &f, DECAL_ABOVE, under)
		outside := decal_seen(t, &f, DECAL_ABOVE, beside)
		testing.expectf(t, outside == bare, "decal %d: beside it the surface is as it was: %v, %v", i, outside, bare)
		testing.expect(t, len(r.scene.decals) == 1 && r.targets.decals != 0 && decal_memory(r) == 0, "the decal targets take ranges of the heap of the transient targets, no memory of their own")
		switch i {
		case 0:
			testing.expectf(t, seen.albedo.rgb == {255, 0, 0} && seen.normal == bare.normal, "a color decal changes the color alone: %v", seen)
		case 1:
			n := seen.normal
			testing.expectf(t, seen.albedo == bare.albedo && abs(n.x - 0.5) < 0.03 && abs(n.y - 0.866) < 0.03 && abs(n.z) < 0.03 && abs(n.w - bare.normal.w) < 0.01,
				"a normal decal turns the normal alone, as its map turns it: %v", seen)
		case 2:
			testing.expectf(t, seen.albedo.rgb == bare.albedo.rgb && seen.albedo.a == 255 && abs(seen.normal.w - 0.2) < 0.02 && seen.normal.xyz == bare.normal.xyz,
				"a surface decal gives its roughness and metallic alone: %v", seen)
		case 3:
			testing.expectf(t, abs(seen.albedo.r - srgb_byte(0.75)) <= 2 && abs(seen.albedo.g - srgb_byte(0.25)) <= 2,
				"half a red decal over gray: %v", seen)
		}
	}
	// Decals placed as one batch are drawn as the same decals of the scene are, each of its instances.
	batch, problem := batch_set(r, 0, r.world_key, {mesh = quad, material = 2, tint = 1}, {batch_instance({}, 1, 1), batch_instance(beside, 1, 1)})
	testing.expect(t, batch != 0, problem)
	testing.expect(t, scene_given(r, {ground}, nil, {}, {}), r.error)
	for at in ([2]Vec3{under, beside}) {
		seen := decal_seen(t, &f, DECAL_ABOVE, at)
		testing.expectf(t, seen.albedo.rgb == {255, 0, 0} && seen.normal == bare.normal, "a decal of a batch at %v changes the color alone: %v", at, seen)
	}
	testing.expect_value(t, len(r.scene.decals), 2)
	batch_remove(r, batch)
	// The decals go, and the surface is as it was.
	testing.expect(t, scene_given(r, {ground}, nil, {}, {}), r.error)
	testing.expect(t, decal_seen(t, &f, DECAL_ABOVE, under) == bare && decal_memory(r) == 0 && len(r.scene.decals) == 0)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A decal over a floor a wall shadows from a light that casts shadows is lit
// as the floor beside it: its surface is that of the floor, lit with it, so
// no light goes through the wall onto it.
@(test)
a_decal_in_the_shadow_of_a_wall_takes_the_light_of_the_floor :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 96, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	white := DEFAULT_MATERIAL
	white.base_color, white.roughness = {0.8, 0.8, 0.8}, 1
	mud := decal_material({0.8, 0.8, 0.8}, 1, {.Color, .Normal, .Surface})
	mud.roughness = 1
	materials_set(r, {white, mud})
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	// A wall at x = 0 from the floor to 3 m, between the light and the floor past it.
	wall := Instance_Desc{object_id = 2, mesh = quad, transform = {0, -1, 0, 0, 3, 0, 0, 1.5, 0, 0, 6, 0, 0, 0, 0, 1}, material = 1, tint = 1}
	decal := Instance_Desc{object_id = 3, mesh = quad, transform = decal_placed({1.5, 0, 0}, {1, 1, 1}), material = 2, tint = 1}
	lamp := Light_Desc{position = {-1, 2, 0}, color = {1, 1, 1}, intensity = 20, range = 12}
	// Over the top of the wall, in its plane: both sides of it show.
	camera := Camera{position = {0, 8, 5}, forward = {0, -8, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	shadowed, open := Vec3{1.5, 0, 0.1}, Vec3{-1.5, 0, 0.1}
	testing.expect(t, scene_given(r, {ground, wall}, {lamp}, {}, {}), r.error)
	floor_dark, floor_lit := decal_lit(t, &f, camera, shadowed), decal_lit(t, &f, camera, open)
	testing.expectf(t, floor_lit.x > 10 * max(floor_dark.x, 1e-6), "the wall shadows the floor past it: %v, %v", floor_dark, floor_lit)
	testing.expect(t, scene_given(r, {ground, wall, decal}, {lamp}, {}, {}), r.error)
	under := decal_lit(t, &f, camera, shadowed)
	testing.expectf(t, abs(under.x - floor_dark.x) <= 1e-3 * floor_lit.x, "the decal is as dark as the floor under it: %v, %v", under, floor_dark)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Four decals over one place compose by their order, whatever the order of
// their instances, and give the same surface from every side of an orbit.
@(test)
decal_layers_compose_in_their_order_from_every_side :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	gray := DEFAULT_MATERIAL
	gray.base_color = {0.2, 0.2, 0.2}
	colors := [4]Vec3{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {1, 1, 1}}
	layers := [5]Material_Desc{gray, {}, {}, {}, {}}
	for color, order in colors {layers[order + 1] = decal_material(color, 0.5, {.Color}, i32(order))}
	materials_set(r, layers[:])
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	expected := Vec3{0.2, 0.2, 0.2}
	for color in colors {expected = expected * 0.5 + color * 0.5}
	given := [2][4]int{{3, 1, 0, 2}, {0, 1, 2, 3}}
	first: [4]int
	for order, k in given {
		instances := [5]Instance_Desc{ground, {}, {}, {}, {}}
		for layer, i in order {
			instances[i + 1] = {object_id = u64(i + 2), mesh = quad, transform = decal_placed({}, {2, 1, 2}), material = Material_Handle(layer + 2), tint = 1}
		}
		testing.expect(t, scene_given(r, instances[:], nil, {}, {}), r.error)
		for angle in 0 ..< 4 {
			a := f32(angle) * math.PI / 2 + 0.3
			eye := Vec3{3 * math.cos(a), 2.5, 3 * math.sin(a)}
			camera := Camera{position = eye, forward = -eye, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
			seen := decal_seen(t, &f, camera, {0.1, 0, -0.1}).albedo
			if k == 0 && angle == 0 {
				first = seen
				testing.expectf(t, abs(seen.r - srgb_byte(expected.x)) <= 3 && abs(seen.g - srgb_byte(expected.y)) <= 3 && abs(seen.b - srgb_byte(expected.z)) <= 3,
					"red, green, blue then white, each at half over gray: %v, expected %v", seen, expected)
			}
			testing.expectf(t, seen == first, "given in order %v, from the side %d: %v, first %v", order, angle, seen, first)
		}
	}
	orders := make([]i16, len(r.scene.decals), context.temp_allocator)
	for entry, i in r.scene.decals {orders[i] = entry.order}
	testing.expect(t, slice.is_sorted(orders) && len(r.scene.decal_runs) == 1, "one run of the four, in their order")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A scene that has had decals and has none again draws the same image, byte
// for byte, as before it had them, with no decal pass: the decal targets
// share the memory of the other transient targets, which each stage writes
// before it reads.
@(test)
a_scene_without_decals_draws_no_decal_pass_and_the_same_image :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	gray := DEFAULT_MATERIAL
	gray.base_color = {0.6, 0.5, 0.4}
	materials_set(r, {gray, decal_material({1, 0, 0}, 1, {.Color, .Emission}), decal_material({1, 0, 0}, 1, {.Color})})
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	image :: proc(t: ^testing.T, f: ^Fixture) -> (pixels: []u8, decal_pass: bool) {
		for _ in 0 ..< 3 {testing.expect(t, fixture_frame(f, {camera = DECAL_ABOVE}), f.renderer.error)}
		rhi.device_wait_idle(f.device)
		for timing in renderer_stats(f.renderer).timings {decal_pass ||= timing.name == "decals"}
		ok: bool
		pixels, _, _, ok = renderer_capture(f.renderer, context.temp_allocator)
		testing.expect(t, ok)
		return
	}
	testing.expect(t, scene_given(r, {ground}, nil, sun, {}), r.error)
	before, drawn := image(t, &f)
	testing.expect(t, !drawn && decal_memory(r) == 0, "no decal pass, no memory for decals")
	decal := Instance_Desc{object_id = 2, mesh = quad, transform = decal_placed({0.3, 0, 0}, {1, 1, 1}), material = 2, tint = 1}
	far := decal
	far.transform[0, 3] = 200
	testing.expect(t, scene_given(r, {ground, far}, nil, sun, {}), r.error)
	outside, drawn_far := image(t, &f)
	testing.expect(t, !drawn_far && slice.equal(outside, before) && r.targets.decals == 0,
	               "a decal outside the view asks for no pass or attachments")
	color := decal
	color.object_id, color.material = 3, 3
	testing.expect(t, scene_given(r, {ground, far, color}, nil, sun, {}), r.error)
	painted, drawn_color := image(t, &f)
	testing.expect(t, drawn_color && rhi.texture_desc(f.device, r.targets.decals).layers == 3 && !slice.equal(painted, before),
	               "an unseen emitter adds no target to a color decal")
	testing.expect(t, scene_given(r, {ground, decal}, nil, sun, {}), r.error)
	with, drawn_with := image(t, &f)
	testing.expect(t, drawn_with && rhi.texture_desc(f.device, r.targets.decals).layers == 4 && decal_memory(r) == 0 && !slice.equal(with, before), "a decal that emits has its pass and the emission target, in the heap")
	reserved := r.targets.decals
	testing.expect(t, scene_given(r, {ground, far}, nil, sun, {}), r.error)
	away, drawn_away := image(t, &f)
	testing.expect(t, !drawn_away && slice.equal(away, before) && r.targets.decals == reserved,
	               "leaving the frustum stops the pass without rebuilding the heap")
	testing.expect(t, scene_given(r, {ground, decal}, nil, sun, {}), r.error)
	again, drawn_again := image(t, &f)
	testing.expect(t, drawn_again && slice.equal(again, with) && r.targets.decals == reserved)
	testing.expect(t, scene_given(r, {ground}, nil, sun, {}), r.error)
	after, drawn_after := image(t, &f)
	testing.expect(t, !drawn_after && r.targets.decals == 0 &&
	               slice.equal(after, before), "removing the last decal releases the targets and restores the original image")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(private = "file")
projected_red :: proc(position, scale: Vec3, color: Vec4, writes := asset.Decal_Writes{.Color}) -> Projected_Decal {
	return {to_world = decal_placed(position, scale), color = color, texture = max(u32), normal_map = max(u32), writes = writes}
}

// The base color and normal inspections, as read_albedo and read_normal give
// them, of the points of the world with what each frame projects on them.
@(private = "file")
projected_seen :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, at: []Vec3, decals: []Projected_Decal) -> (seen: [2]Decal_Seen) {
	r := f.renderer
	pixels := make([][4]f16, int(r.targets.width * r.targets.height), context.temp_allocator)
	for mode in ([2]Debug_View{.Albedo, .Normal}) {
		frame_projected_decals(r, decals)
		testing.expect(t, fixture_frame(f, {camera = camera, inspection = {mode = mode}}), r.error)
		rhi.device_wait_idle(f.device)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
		for point, i in at {
			p := decal_pixel(r, camera, point)
			c := pixels[p.y * int(r.targets.width) + p.x]
			v := Vec4{f32(c.x), f32(c.y), f32(c.z), f32(c.w)}
			if mode == .Albedo {
				seen[i].albedo = {srgb_byte(v.x), srgb_byte(v.y), srgb_byte(v.z), int(math.round(v.w * 255))}
			} else {
				seen[i].normal = {v.x * 2 - 1, v.y * 2 - 1, v.z * 2 - 1, v.w}
			}
		}
	}
	return
}

// Decals projected into a box go over each other in the order given and over
// the mesh decals, by what each writes, on the surfaces inside their box
// alone, without a decal target of the view.
@(test)
projected_decals_compose_in_order_over_the_mesh_decals :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := DEFAULT_MATERIAL
	floor.base_color, floor.roughness = {0, 0, 0}, 0.8
	materials_set(r, {floor, decal_material({1, 1, 1}, 1, {.Color})})
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	mesh := Instance_Desc{object_id = 2, mesh = quad, transform = decal_placed({}, {1, 1, 1}), material = 2, tint = 1}
	under, beside := Vec3{0.1, 0, 0.1}, Vec3{1.2, 0, 0}
	at := []Vec3{under, beside}
	red, blue := projected_red({}, {1, 1, 1}, {1, 0, 0, 0.5}), projected_red({}, {1, 1, 1}, {0, 0, 1, 0.5})
	wet := projected_red({}, {1, 1, 1}, {0, 1, 0, 0.5}, {.Surface})
	wet.roughness, wet.metallic = 0.2, 1
	over := projected_red({0, 1, 0}, {1, 1, 1}, {0, 1, 0, 1}) // its box ends half a metre over the floor
	Case :: struct {name: string, mesh: bool, decals: []Projected_Decal, linear: Vec3, roughness: f32}
	for c in ([]Case{
		{"none", false, {}, {0, 0, 0}, 0.8},
		{"red then blue", false, {red, blue}, {0.25, 0, 0.5}, 0.8},
		{"blue then red", false, {blue, red}, {0.5, 0, 0.25}, 0.8},
		{"a polish", false, {wet}, {0, 0, 0}, 0.5},
		{"over the floor", false, {over}, {0, 0, 0}, 0.8},
		{"a mesh decal", true, {}, {1, 1, 1}, 0.8},
		{"red then blue over a mesh decal", true, {red, blue}, {0.5, 0.25, 0.75}, 0.8},
	}) {
		instances := []Instance_Desc{ground, mesh}
		testing.expect(t, scene_given(r, instances[:2 if c.mesh else 1], nil, {}, {}), r.error)
		seen := projected_seen(t, &f, DECAL_ABOVE, at, c.decals)
		want := [3]int{srgb_byte(c.linear.x), srgb_byte(c.linear.y), srgb_byte(c.linear.z)}
		got := seen[0].albedo
		testing.expectf(t, abs(got.r - want.r) <= 3 && abs(got.g - want.g) <= 3 && abs(got.b - want.b) <= 3, "%s: %v, not %v", c.name, got, want)
		testing.expectf(t, abs(seen[0].normal.w - c.roughness) < 0.01, "%s: roughness %f", c.name, seen[0].normal.w)
		testing.expectf(t, seen[1].albedo.rgb == {} && abs(seen[1].normal.w - 0.8) < 0.01, "%s: beside it the floor is as it was: %v", c.name, seen[1])
		testing.expectf(t, (r.targets.decals != 0) == c.mesh, "%s: only a mesh decal takes targets", c.name)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A decal on a step stays on it up to the silhouette: the pixels of the floor
// far under its edge show the floor alone, those of the step the decal whole.
// Its sides, which the projection runs along, fade.
@(test)
a_projected_decal_ends_at_the_silhouette_of_its_surface :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 128, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := DEFAULT_MATERIAL
	floor.base_color = {0, 0, 0}
	materials_set(r, {floor})
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({0, -4, 0}, {20, 1, 20}), material = 1, tint = 1}
	step := Instance_Desc{object_id = 2, mesh = quad, transform = decal_placed({}, {1, 1, 1}), material = 1, tint = 1}
	testing.expect(t, scene_given(r, {ground, step}, nil, {}, {}), r.error)
	decal := projected_red({}, {3, 1, 3}, {1, 0, 0, 1})
	decal.fade = 0.3
	frame_projected_decals(r, {decal})
	testing.expect(t, fixture_frame(&f, {camera = DECAL_ABOVE, inspection = {mode = .Albedo}}), r.error)
	rhi.device_wait_idle(f.device)
	w, h := int(r.targets.width), int(r.targets.height)
	pixels := make([][4]f16, w * h, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	low, high := decal_pixel(r, DECAL_ABOVE, {-0.5, 0, -0.5}), decal_pixel(r, DECAL_ABOVE, {0.5, 0, 0.5})
	red, mixed, stray := 0, 0, 0
	for y in 0 ..< h {
		for x in 0 ..< w {
			c := f32(pixels[y * w + x].x)
			inside := x > low.x && x < high.x && y > low.y && y < high.y
			outside := x < low.x - 1 || x > high.x + 1 || y < low.y - 1 || y > high.y + 1
			if c > 0.99 {red += 1} else if c > 0.01 {mixed += 1}
			if inside && c < 0.99 || outside && c > 0.01 {stray += 1}
		}
	}
	testing.expectf(t, red > 100 && mixed == 0 && stray == 0, "%d pixels red, %d in between, %d on the wrong surface", red, mixed, stray)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A surface on the very face of the box takes the decal whole from every side: rounding leaves no hole in it.
@(test)
a_projected_decal_covers_a_surface_on_the_face_of_its_box :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 128, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := DEFAULT_MATERIAL
	floor.base_color = {0, 0, 0}
	materials_set(r, {floor})
	turned := mm.transform_matrix({position = {3.5, 1.2, -3}, rotation = mm.quat_axis_angle({0, 1, 0}, 0.7), scale = {1.2, 1, 1.2}})
	top := Instance_Desc{object_id = 1, mesh = decal_quad(r), transform = turned, material = 1, tint = 1}
	testing.expect(t, scene_given(r, {top}, nil, {}, {}), r.error)
	decal := projected_red({3.5, 0, -3}, {3.4, 2.4, 3.4}, {1, 0, 0, 1})
	pixels := make([][4]f16, int(r.targets.width * r.targets.height), context.temp_allocator)
	for angle in 0 ..< 5 {
		a := f32(angle) * 1.3
		away := Vec3{1.1 * math.cos(a), 0.9, 1.1 * math.sin(a)}
		camera := Camera{position = Vec3{3.5, 1.2, -3} + away, forward = -away, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		frame_projected_decals(r, {decal})
		testing.expect(t, fixture_frame(&f, {camera = camera, inspection = {mode = .Albedo}}), r.error)
		rhi.device_wait_idle(f.device)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
		holes, shown := 0, 0
		for y in 44 ..< 84 {
			for x in 44 ..< 84 {
				shown += 1
				if f32(pixels[y * int(r.targets.width) + x].x) < 0.99 {holes += 1}
			}
		}
		testing.expectf(t, holes == 0, "from the side %d, %d of %d pixels show the surface alone", angle, holes, shown)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// More decals than a thread of a tile tests keep their order, and past what a view draws the lower ones go.
@(test)
many_projected_decals_keep_their_order :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {DEFAULT_MATERIAL})
	ground := Instance_Desc{object_id = 1, mesh = decal_quad(r), transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	testing.expect(t, scene_given(r, {ground}, nil, {}, {}), r.error)
	decals := make([]Projected_Decal, abi.PROJECTED_DECALS_MAX + 5, context.temp_allocator)
	for count in ([]int{40, 100, len(decals)}) {
		for &d, i in decals[:count] {d = projected_red({}, {1, 1, 1}, {1, 0, 0, 1} if i < count - 1 else {0, 0, 1, 1})}
		seen := projected_seen(t, &f, DECAL_ABOVE, {{0.1, 0, 0.1}}, decals[:count])
		testing.expectf(t, seen[0].albedo.rgb == {0, 0, 255}, "%d decals: the last one is on top: %v", count, seen[0].albedo)
		testing.expect_value(t, r.stats.projected_decals_dropped, u32(max(count - abi.PROJECTED_DECALS_MAX, 0)))
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A decal behind the camera runs no pass, takes no target and leaves the image
// as it was, byte for byte; one that shows takes no memory of a target. The
// frames after the first of each make nothing.
@(test)
projected_decals_cost_nothing_out_of_sight :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings(), desc = {allocator = mem.tracking_allocator(&tracker)}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {DEFAULT_MATERIAL})
	ground := Instance_Desc{object_id = 1, mesh = decal_quad(r), transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	sun := Sun_Desc{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, {ground}, nil, sun, {}), r.error)
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	image :: proc(t: ^testing.T, f: ^Fixture, decals: []Projected_Decal) -> (pixels: []u8, pass: bool) {
		r := f.renderer
		for _ in 0 ..< 4 {
			frame_projected_decals(r, decals)
			testing.expect(t, fixture_frame(f, {camera = DECAL_ABOVE}), r.error)
		}
		rhi.device_wait_idle(f.device)
		for timing in renderer_stats(r).timings {pass ||= timing.name == "decal tiles" || timing.name == "decals"}
		ok: bool
		pixels, _, _, ok = renderer_capture(r, context.temp_allocator)
		testing.expect(t, ok)
		return
	}
	before, _ := image(t, &f, nil)
	glow := projected_red({}, {1, 1, 1}, {1, 0, 0, 1}, {.Color, .Emission})
	glow.emission = 1000
	behind := glow
	behind.to_world = decal_placed({0, 6, 0}, {1, 1, 1})
	away, ran := image(t, &f, {behind})
	testing.expect(t, !ran && slice.equal(away, before) && r.targets.decals == 0 && r.main.targets.decals == 0, "a decal out of the frustum changes nothing")
	with, drawn := image(t, &f, {behind, glow})
	testing.expect(t, drawn && !slice.equal(with, before) && r.targets.decals == 0, "a decal that shows and emits needs no target")
	device, allocations := rhi.device_stats(f.device), tracker.total_allocation_count
	for k in 0 ..< 4 {
		decals := [2]Projected_Decal{behind, glow}
		decals[1].to_world = decal_placed({0.05 * f32(k), 0, 0}, {1, 1, 1})
		frame_projected_decals(r, decals[:])
		testing.expect(t, fixture_frame(&f, {camera = DECAL_ABOVE}), r.error)
	}
	testing.expect_value(t, tracker.total_allocation_count, allocations)
	testing.expect_value(t, rhi.device_stats(f.device), device)
	after, _ := image(t, &f, nil)
	testing.expect(t, slice.equal(after, before))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The bytes of the decal targets keep the dark colors and the still normals of mesh decals at any coverage.
@(test)
the_decal_targets_keep_dark_colors_and_still_normals :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := DEFAULT_MATERIAL
	floor.base_color = {0, 0, 0}
	quad := decal_quad(r)
	ground := Instance_Desc{object_id = 1, mesh = quad, transform = decal_placed({}, {20, 1, 20}), material = 1, tint = 1}
	top := Instance_Desc{object_id = 2, mesh = quad, transform = decal_placed({}, {1, 1, 1}), material = 2, tint = 1}
	under := Vec3{0.1, 0, 0.1}
	bare: Decal_Seen
	for opacity, i in ([]f32{0, 0.2, 0.37, 0.5, 0.83, 1}) {
		materials_set(r, {floor, decal_material({0.01, 0.02, 0.04}, opacity, {.Color, .Normal})})
		testing.expect(t, scene_given(r, {ground, top}, nil, {}, {}), r.error)
		seen := decal_seen(t, &f, DECAL_ABOVE, under)
		if i == 0 {bare = seen; continue}
		testing.expect_value(t, rhi.texture_desc(f.device, r.targets.decals).format, rhi.Format.RGBA8_Srgb)
		for linear, k in ([3]f32{0.01, 0.02, 0.04}) {
			testing.expectf(t, abs(seen.albedo[k] - srgb_byte(linear * opacity)) <= 1, "opacity %f: %v", opacity, seen.albedo)
		}
		testing.expectf(t, seen.normal.xyz == bare.normal.xyz, "opacity %f turned a still normal: %v, %v", opacity, seen.normal, bare.normal)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The memory the decal targets of the view hold of their own.
@(private = "file")
decal_memory :: proc(r: ^Renderer) -> (bytes: u64) {
	return rhi.texture_bytes(r.device, r.targets.decals)
}

// The target of the decals keeps its slice for emission while the camera looks away from the only decal that emits: the
// others go on drawing into it as they did, and as in a view that never saw the one that emits.
@(test)
decals_draw_alike_once_the_one_that_emits_leaves_the_view :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, decal_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	floor := DEFAULT_MATERIAL
	floor.base_color, floor.roughness = {0.5, 0.5, 0.5}, 0.8
	glow := decal_material({0, 1, 0}, 1, {.Color, .Emission})
	glow.emission = {0, 5, 0}
	materials_set(r, {floor, decal_material({0.8, 0.1, 0.05}, 0.5, {.Color, .Surface}), glow})
	quad := decal_quad(r)
	AWAY :: Vec3{12, 0, 0}
	testing.expect(t, scene_given(r, {
		{object_id = 1, mesh = quad, transform = decal_placed({}, {60, 1, 60}), material = 1, tint = 1},
		{object_id = 2, mesh = quad, transform = decal_placed({}, {1, 1, 1}), material = 2, tint = 1},
		{object_id = 3, mesh = quad, transform = decal_placed(AWAY, {1, 1, 1}), material = 3, tint = 1},
	}, nil, {}, {}), r.error)
	under := Vec3{0.1, 0, 0.1}
	wanted := decal_seen(t, &f, DECAL_ABOVE, under)
	testing.expect_value(t, rhi.texture_desc(f.device, r.targets.decals).layers, 3)
	beside := DECAL_ABOVE
	beside.position += AWAY
	decal_seen(t, &f, beside, under + AWAY)
	testing.expect_value(t, rhi.texture_desc(f.device, r.targets.decals).layers, 4)
	back := decal_seen(t, &f, DECAL_ABOVE, under)
	testing.expect_value(t, rhi.texture_desc(f.device, r.targets.decals).layers, 4)
	for c in 0 ..< 4 {testing.expectf(t, abs(back.albedo[c] - wanted.albedo[c]) <= 1, "the decal shows %v, not %v", back.albedo, wanted.albedo)}
	testing.expectf(t, abs(back.normal.w - wanted.normal.w) < 0.01, "its roughness is %v, not %v", back.normal.w, wanted.normal.w)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
