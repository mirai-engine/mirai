package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/geom"
import mm "mirai:std/math"

// No temporal jitter, so a pixel center always shows the same surface point.
// Shadows are checked ray by ray, at single pixels of small images: the
// fixtures draw with the reference of the lights, whose every pixel traces
// its own rays.
@(private = "file")
material_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	s.taa = false
	return s
}

// A unit square on the ground facing up. u grows with +X and v with +Z, so a
// camera above it with -Z as its up shows the image upright.
@(private = "file")
ground_quad :: proc(r: ^Renderer, material: Material_Handle = 0) -> Mesh_Handle {
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}, material = material}}
	indices := [6]u32{0, 2, 1, 0, 3, 2}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

@(private = "file")
OVERHEAD :: Camera{position = {0, 2, 0}, forward = {0, -2, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

@(private = "file")
scale_matrix :: proc(scale: f32) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale, scale, scale
	return m
}

@(private = "file")
target_pixel :: proc(r: ^Renderer, camera: Camera, world: Vec3, output: bool = false) -> [2]int {
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{world.x, world.y, world.z, 1}
	ndc := clip.xy / clip.w
	width := r.targets.output_width if output else r.targets.width
    height := r.targets.output_height if output else r.targets.height
    return {int((ndc.x * 0.5 + 0.5) * f32(width)), int((0.5 - ndc.y * 0.5) * f32(height))}
}

// G-buffer base color (sRGB bytes) and metallic (alpha) at a world position.
@(private = "file")
read_albedo :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> [4]int {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	pixels := make([]u8, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.albedo, pixels), rhi.device_error(f.device))
	p := target_pixel(r, camera, world)
	i := (p.y * int(r.targets.width) + p.x) * 4
	return {int(pixels[i]), int(pixels[i + 1]), int(pixels[i + 2]), int(pixels[i + 3])}
}

// G-buffer shading normal and roughness (w) at a world position.
@(private = "file")
read_normal :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> Vec4 {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	normals := make([][2]u16, int(r.targets.width * r.targets.height), context.temp_allocator)
	surfaces := make([][4]u8, int(r.targets.width * r.targets.height), context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.normal, mem.slice_data_cast([]u8, normals)) && golden_read_texture(f.device, r.targets.surface, mem.slice_data_cast([]u8, surfaces)), rhi.device_error(f.device))
	p := target_pixel(r, camera, world)
	i := p.y * int(r.targets.width) + p.x
	normal, roughness := mm.octahedral_decode({f32(normals[i].x), f32(normals[i].y)} / 65535 * 2 - 1), f32(surfaces[i].r) / 255
	return {normal.x, normal.y, normal.z, roughness}
}

// G-buffer linear depth at a world position: 0 where nothing was drawn.
@(private = "file")
read_depth :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> f32 {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	depths := make([]f32, int(r.targets.width * r.targets.height), context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.linear_depth, mem.slice_data_cast([]u8, depths)), rhi.device_error(f.device))
	p := target_pixel(r, camera, world)
	return depths[p.y * int(r.targets.width) + p.x]
}

// The base color of the G-buffer (sRGB bytes), zero where nothing was drawn:
// there it holds nothing defined.
@(private)
albedo_drawn :: proc(t: ^testing.T, device: ^rhi.Device, r: ^Renderer, pixels: []u8, loc := #caller_location) -> bool {
	depths := make([]f32, int(r.targets.width * r.targets.height), context.temp_allocator)
	if !testing.expect(t, golden_read_texture(device, r.targets.albedo, pixels, loc) && golden_read_texture(device, r.targets.linear_depth, mem.slice_data_cast([]u8, depths), loc), rhi.device_error(device), loc = loc) {return false}
	for depth, i in depths {if depth == 0 {mem.zero_slice(pixels[i * 4:][:4])}}
	return true
}

@(private = "file")
near_bytes :: proc(a, b: [4]int, tolerance: int) -> bool {
	for i in 0 ..< 4 {if abs(a[i] - b[i]) > tolerance {return false}}
	return true
}

@(private = "file")
frames :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, count: int, mode := Debug_View.None) {
	for _ in 0 ..< count {testing.expect(t, renderer_frame(f.renderer, {camera = camera, inspection = {mode = mode}}), f.renderer.error)}
}

// A view that fades out the body of its player leaves out as many of its
// pixels as the fade, all of them at 1; the view of another player and a
// view that hides nothing draw it whole.
@(test)
a_view_fades_out_the_body_of_its_player_by_a_share_of_its_pixels :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	materials_set(r, {red})
	quad := ground_quad(r, 1)
	wide := Mat4{4, 0, 0, 0, 0, 1, 0, 0, 0, 0, 4, 0, 0, 0, 0, 1}
	scene_given(r, {{object_id = 1, mesh = quad, transform = wide, tint = {1, 1, 1}, owner = 1}}, nil, {}, {})
	Case :: struct {own: u8, fade: f32, drawn: int}
	ALL :: 64 * 64
	cases := [?]Case{{0, 0, ALL}, {1, 0, ALL}, {1, 0.25, ALL * 3 / 4}, {1, 0.5, ALL / 2}, {1, 1, 0}, {2, 1, ALL}}
	pixels := make([]u8, ALL * 4, context.temp_allocator)
	for c in cases {
		camera := OVERHEAD
		camera.own, camera.fade = c.own, c.fade
		frames(t, &f, camera, 2)
		rhi.device_wait_idle(f.device)
		albedo_drawn(t, f.device, r, pixels)
		drawn := 0
		for i in 0 ..< ALL {if pixels[i * 4] > 200 {drawn += 1}}
		testing.expectf(t, drawn == c.drawn, "own %d, fade %v: %d pixels of the body, not %d", c.own, c.fade, drawn, c.drawn)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A view leaves out the layers it does not draw of its own body only: the
// head of another body in the same view, and the own head in a view that
// leaves out nothing, are drawn; the layers it does not draw at all it does
// not draw of any body.
@(test)
a_view_hides_the_head_of_its_own_body_and_no_other :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	materials_set(r, {red})
	quad := ground_quad(r, 1)
	wide := Mat4{4, 0, 0, 0, 0, 1, 0, 0, 0, 0, 4, 0, 0, 0, 0, 1}
	HEAD_LAYER :: u32(1) << 15
	scene_given(r, {{object_id = 1, mesh = quad, transform = wide, tint = {1, 1, 1}, layers = HEAD_LAYER, owner = 1}}, nil, {}, {})
	ALL :: 64 * 64
	Case :: struct {own: u8, own_hidden, layers: u32, drawn: int}
	cases := [?]Case{
		{1, HEAD_LAYER, 0, 0},     // the own head, seen from the eyes
		{2, HEAD_LAYER, 0, ALL},   // another body's head in the same view
		{1, 0, 0, ALL},            // a view that leaves out nothing of its body
		{0, HEAD_LAYER, 0, ALL},   // no local body: no head to leave out
		{2, 0, 1, 0},              // a view that does not draw the layer at all
	}
	pixels := make([]u8, ALL * 4, context.temp_allocator)
	for c in cases {
		camera := OVERHEAD
		camera.own, camera.own_hidden, camera.layers = c.own, c.own_hidden, c.layers
		frames(t, &f, camera, 2)
		rhi.device_wait_idle(f.device)
		albedo_drawn(t, f.device, r, pixels)
		drawn := 0
		for i in 0 ..< ALL {if pixels[i * 4] > 200 {drawn += 1}}
		testing.expectf(t, drawn == c.drawn, "own %d, own_hidden %#x, layers %#x: %d pixels of the head, not %d", c.own, c.own_hidden, c.layers, drawn, c.drawn)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_texture_is_upright_and_keeps_its_colors :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Four quadrants, from the top: red, green / blue, gray. Their centers are
	// far from any other color, whatever the filter.
	SIZE :: 8
	quadrants := [4][4]u8{{255, 0, 0, 255}, {0, 255, 0, 255}, {0, 0, 255, 255}, {128, 128, 128, 255}}
	image: [SIZE * SIZE * 4]u8
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			color := quadrants[(y / (SIZE / 2)) * 2 + x / (SIZE / 2)]
			for channel, c in color {image[(y * SIZE + x) * 4 + c] = channel}
		}
	}
	texture, added := texture_add(r, {pixels = image[:], width = SIZE, height = SIZE, srgb = true, name = "quadrants"})
	testing.expect(t, added, r.error)
	material := DEFAULT_MATERIAL
	material.metallic = 0.25
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	metallic := 64
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.25, 0, -0.25}), {255, 0, 0, metallic}, 3), "top left is the first texel: %v", read_albedo(t, &f, OVERHEAD, {-0.25, 0, -0.25}))
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {0.25, 0, -0.25}), {0, 255, 0, metallic}, 3), "top right: %v", read_albedo(t, &f, OVERHEAD, {0.25, 0, -0.25}))
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}), {0, 0, 255, metallic}, 3), "bottom left: %v", read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}))
	// A compressed color has 5, 6 and 5 bits per channel.
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {0.25, 0, 0.25}), {128, 128, 128, metallic}, 6), "an sRGB texel keeps its value: %v", read_albedo(t, &f, OVERHEAD, {0.25, 0, 0.25}))

	// The tint and the factor multiply the texture; scale and offset move it.
	material.base_color = {1, 0.5, 1}
	material.maps.base_color.scale = {0.5, 0.5}
	material.maps.base_color.offset = {0.5, 0}
	materials_set(r, {material})
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 0}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	// The whole quad now shows the top right quadrant: green.
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}), {0, 188, 0, metallic}, 3), "half of green: %v", read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_instance_overrides_the_mesh_materials :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red, blue := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	blue.base_color = {0, 0, 1}
	blue.roughness = 0.5
	materials_set(r, {red, blue})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {}), {255, 0, 0, 0}, 2), "the mesh's own material: %v", read_albedo(t, &f, OVERHEAD, {}))
	testing.expectf(t, abs(read_normal(t, &f, OVERHEAD, {}).w - 1) < 0.01, "roughness of the default: %v", read_normal(t, &f, OVERHEAD, {}))
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = 2, tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {}), {0, 0, 255, 0}, 2), "the material of the instance: %v", read_albedo(t, &f, OVERHEAD, {}))
	testing.expectf(t, abs(read_normal(t, &f, OVERHEAD, {}).w - 0.5) < 0.01, "its roughness: %v", read_normal(t, &f, OVERHEAD, {}))
	// A row past the table is ignored instead of read out of bounds.
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = 40, tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {}), {255, 0, 0, 0}, 2), "an unknown row keeps the mesh's material: %v", read_albedo(t, &f, OVERHEAD, {}))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_mips_average_light_and_follow_distance :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	SIZE :: 64
	image := make([]u8, SIZE * SIZE * 4)
	defer delete(image)
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			value: u8 = 255 if (x + y) % 2 == 0 else 0
			at := (y * SIZE + x) * 4
			image[at], image[at + 1], image[at + 2], image[at + 3] = value, value, value, 255
		}
	}
	texture, added := texture_add(r, {pixels = image, width = SIZE, height = SIZE, srgb = true, name = "checker"})
	testing.expect(t, added, r.error)
	testing.expect_value(t, rhi.texture_desc(f.device, r.textures.textures[0]).mip_levels, u32(7))
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	// The quad covers about 8 pixels: each one spans several texels.
	far := OVERHEAD
	far.position = {0, 7, 0}
	frames(t, &f, far, 2)
	// Half of the light is sRGB 188; averaging the encoded bytes would give 128,
	// and reading the full-size level would give black or white.
	center := read_albedo(t, &f, far, {})
	testing.expectf(t, abs(center.r - 188) <= 6 && abs(center.g - 188) <= 6 && abs(center.b - 188) <= 6, "a distant checker is its average light: %v", center)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
texture_table_has_a_budget :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.texture_max_size = 4
	if !fixture_init(t, &f, 32, 32, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	image: [16 * 16 * 4]u8
	for &b in image {b = 200}
	_, ok := texture_add(r, {pixels = image[:], width = 16, height = 16, name = "large"})
	testing.expect(t, ok, r.error)
	desc := rhi.texture_desc(f.device, r.textures.textures[0])
	testing.expect(t, desc.width == 4 && desc.height == 4 && desc.mip_levels == 3, "an image over the size limit starts at the level that fits")
	testing.expect_value(t, r.textures.bytes, u64((16 + 4 + 1) * 4))
	_, ok = texture_add(r, {pixels = image[:5 * 3 * 4], width = 5, height = 3, srgb = true, name = "odd"})
	testing.expect(t, ok, r.error)
	desc = rhi.texture_desc(f.device, r.textures.textures[1])
	testing.expect(t, desc.width == 2 && desc.height == 1 && desc.mip_levels == 2, "sizes that are not powers of two are reduced like the rest")
	_, ok = texture_add(r, {pixels = image[:8], width = 2, height = 2, name = "short"})
	testing.expect(t, !ok, "pixels that do not cover the image are rejected")
	// The table grows past the entries it starts with.
	for texture_count(r) < rhi.TEXTURE_TABLE_FIRST + 1 {
		_, ok = texture_add(r, {pixels = image[:4], width = 1, height = 1, name = "filler"})
		testing.expect(t, ok, r.error)
		if !ok {return}
	}
	last := Texture_Handle(texture_count(r))
	testing.expect_value(t, texture_index(r, last), u32(TEXTURE_RESERVED + rhi.TEXTURE_TABLE_FIRST))
	testing.expect_value(t, u32(sky_map(r, last, false).x), texture_index(r, last))
	testing.expect(t, texture_capacity(r) == rhi.texture_table_limit(f.device) - TEXTURE_RESERVED && texture_capacity(r) > rhi.TEXTURE_TABLE_FIRST)
	// A material that names a texture that does not exist renders without it.
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = last + 5
	materials_set(r, {material})
	testing.expect_value(t, r.scene.materials[1].textures[.Base_Color], GPU_NONE)
	textures_clear(r)
	testing.expect_value(t, texture_count(r), 0)
	_, ok = texture_add(r, {pixels = image[:4], width = 1, height = 1, name = "after clear"})
	testing.expect(t, ok, r.error)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_changes_keep_frames_allocation_free :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	texel := [4]u8{90, 160, 220, 255}
	texture, added := texture_add(r, {pixels = texel[:], width = 1, height = 1, srgb = true, name = "texel"})
	testing.expect(t, added, r.error)
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 4)
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for i in 0 ..< 4 {
			material.roughness = 0.2 + 0.2 * f32(i)
			materials_set(r, {material})
			testing.expect(t, !r.scene.instances_dirty && !r.scene.lights_dirty, "a change of values leaves the instances and the lights alone")
			testing.expect(t, renderer_frame(f.renderer, {camera = OVERHEAD}), r.error)
		}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
	testing.expectf(t, abs(read_normal(t, &f, OVERHEAD, {}).w - 0.8) < 0.01, "the last roughness is on screen: %v", read_normal(t, &f, OVERHEAD, {}))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// With the pipeline thread a frame does not wait for the driver to make the
// pipelines of a program whose stages changed since the renderer started (an
// edit in the editor, program_stages_publish): it draws its materials as their
// rows, and the frames after they are made draw the program. A thumbnail, read
// back at once, waits for them.
@(test)
material_program_draws_as_its_rows_until_its_pipelines_are_made :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), desc = {pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The stages of every program changed: their pipelines go.
	program_graphics_destroy(r)
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	floor_mat, wall := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	// Its row is blue; its program paints it red.
	wall.base_color = {0, 0, 1}
	wall.program_id = grid.id
	wall.custom_params = program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&wall.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
	state: Thumbnail_GPU
	defer thumbnail_destroy(f.device, &state)
	positions := [6]Vec3{{-1, 0, -1}, {1, 0, 1}, {1, 0, -1}, {-1, 0, -1}, {-1, 0, 1}, {1, 0, 1}}
	vertices: [6]Thumbnail_Vertex
	for position, i in positions {vertices[i] = {position = position, normal = {0, 1, 0}, tint = {1, 1, 1}}}
	pixels := make([]u8, 64 * 64 * 4)
	defer delete(pixels)
	if testing.expect(t, renderer_thumbnail(r, &state, vertices[:], {wall}, 64, 64, pixels), r.error) {
		center := (32 * 64 + 32) * 4
		testing.expectf(t, pixels[center] > pixels[center + 2] + 70, "a thumbnail draws the program at once: %v", pixels[center:center + 4])
	}
	materials_set(r, {floor_mat, wall})
	quad := ground_quad(r)
	standing := scale_matrix(10)
	standing[1, 1], standing[1, 2], standing[2, 1], standing[2, 2] = 0, -10, 10, 0
	standing[2, 3] = -3
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = standing, material = 2, tint = {1, 1, 1}},
	}, nil, {direction = linalg.normalize(Vec3{0, 0.5, 1}), color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0, 0, 0.05}})
	camera := Camera{position = {0, 2, 2}, forward = {0, -2, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	look :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> [3]f32 {
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(f.renderer)
		testing.expect(t, ok, f.renderer.error)
		if !ok {return {}}
		defer delete(pixels)
		p := target_pixel(f.renderer, camera, {0, 0.3, -3}, true)
		i := (p.y * w + p.x) * 4
		return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
	}
	testing.expect(t, renderer_frame(f.renderer, {camera = camera}), r.error)
	// What a capture waits for until it is 0: the pipelines the frame drew without.
	asked := renderer_pipelines_pending(r)
	testing.expectf(t, asked >= 1, "the frame asked the thread for the pipelines of the program: %d pending", asked)
	late := renderer_pipelines_late(r)
	testing.expect(t, late > 0)
	seen := look(t, &f, camera)
	testing.expectf(t, seen.b > seen.r + 40, "until they are made the wall is its row: %v", seen)
	for renderer_pipelines_pending(r) > 0 {
		renderer_pipelines_wait(r)
		testing.expect_value(t, renderer_pipelines_pending(r), 0)
		renderer_reset_history(r)
		frames(t, &f, camera, 3)
	}
	seen = look(t, &f, camera)
	testing.expectf(t, seen.r > 3 * seen.b, "then it is what its program paints: %v", seen)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The renderer starts with the pipelines of every stage the programs of its
// shaders are drawn with, before any scene has rows of them: no frame draws a
// program as its rows, a camera that turns to a mirror, or to layers, and an
// instance spawned in the middle of a game included.
@(test)
material_program_pipelines_are_made_with_the_renderer :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 48, material_settings(), desc = {pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	programs := [2]^Program{program_find(r, "Grid", .Surface), program_find(r, "Pieces", .Surface)}
	if !testing.expect(t, programs[0] != nil && programs[1] != nil, "the tests have the Grid and Pieces programs") {return}
	testing.expect_value(t, renderer_pipelines_pending(r), 0)
	for program in programs {
		testing.expectf(t, program_graphics(r, &r.pipelines[.Resolve], program.id) != r.pipelines[.Resolve], "the pipeline of %s is made before a frame draws with it", program.name)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A program with a detail (Program.detail) shows where a pixel spans less
// than its detail, its row where a pixel spans more than twice it, and
// between them both in the pattern of the fade; a program without one shows
// at every distance. Measured on the G-buffer of a floor that faces the
// camera, every pixel at the same depth.
@(test)
material_program_gives_its_far_pixels_to_its_row :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	detailed, grid := program_find(r, "Detailed", .Surface), program_find(r, "Grid", .Surface)
	if !testing.expect(t, detailed != nil && grid != nil, "the tests have the Detailed and Grid programs") {return}
	testing.expect_value(t, detailed.detail, f32(0.01))
	testing.expect_value(t, grid.detail, f32(0))
	// Their rows are blue; their programs paint them red.
	near, everywhere := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	near.base_color, everywhere.base_color = {0, 0, 1}, {0, 0, 1}
	near.program_id, everywhere.program_id = detailed.id, grid.id
	near.custom_params, everywhere.custom_params = program_defaults(detailed), program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&everywhere.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
	materials_set(r, {near, everywhere})
	quad := ground_quad(r)
	// The share of the pixels of the view that show the row.
	row_share :: proc(t: ^testing.T, f: ^Fixture, height: f32) -> f32 {
		r := f.renderer
		camera := OVERHEAD
		camera.position.y = height
		frames(t, f, camera, 2)
		rhi.device_wait_idle(f.device)
		pixels := make([]u8, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.albedo, pixels), rhi.device_error(f.device))
		rows := 0
		for i := 0; i < len(pixels); i += 4 {
			if pixels[i + 2] > 200 && pixels[i] < 50 {rows += 1} else {testing.expectf(t, pixels[i] > 200 && pixels[i + 2] < 50, "a pixel is the program or the row: %v", pixels[i:i + 4])}
		}
		return f32(rows) / f32(len(pixels) / 4)
	}
	// A pixel spans 2 tan(30 degrees) / 64 of the height: 0.4 m is under the detail, 3 m over twice it, 0.8 m 1.44 times it.
	for material in 1 ..= 2 {
		scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(20), material = Material_Handle(material), tint = {1, 1, 1}}}, nil, {}, {sky = {1, 1, 1}})
		testing.expectf(t, row_share(t, &f, 0.4) == 0, "material %d: near, the program", material)
		far := row_share(t, &f, 3)
		testing.expectf(t, far == (1 if material == 1 else 0), "material %d: far, the row only past the detail of a program that has one: %v", material, far)
		between := row_share(t, &f, 0.8)
		if material == 1 {testing.expectf(t, between > 0.3 && between < 0.6, "between, the pattern of the fade: %v", between)} else {testing.expect_value(t, between, 0)}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The surfaces the camera sees show what their programs give
// (program_stages.odin), those of the G-buffer and those of the layers of
// glass, not the values of their rows.
@(test)
material_program_shows_on_what_the_camera_sees :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	// Their rows are blue; their program paints them red.
	painted := DEFAULT_MATERIAL
	painted.base_color = {0, 0, 1}
	painted.program_id = grid.id
	painted.custom_params = program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&painted.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
	glass := painted
	glass.alpha_mode, glass.opacity = .Blend, 0.6
	materials_set(r, {painted, glass})
	quad := ground_quad(r)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := OVERHEAD
	camera.position.y = 5
	scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}}}, nil, sun, {})
	floor := screen_color(t, &f, camera, {})
	testing.expectf(t, floor.r > 100 && floor.r > 3 * floor.b, "the floor shows its program: %v", floor)
	// A white floor under a sheet of the glass.
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = placed(4, 1), material = 2, tint = {1, 1, 1}},
	}, nil, sun, {})
	through := screen_color(t, &f, camera, {})
	testing.expectf(t, through.r > 2 * through.b, "the glass shows its program: %v", through)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The parameters of the Pieces program that send its one red piece distance
// metres along +X at progress 0, without turning it.
@(private = "file")
pieces_material :: proc(t: ^testing.T, pieces: ^Program, progress: f64) -> Material_Desc {
	m := DEFAULT_MATERIAL
	m.base_color = {1, 0, 0}
	m.program_id = pieces.id
	m.custom_params = program_defaults(pieces)
	Value :: struct {name: string, value: [4]f64}
	for v in ([]Value{{"progress", {progress, 0, 0, 0}}, {"spread", {}}, {"turn", {}}, {"direction", {1, 0, 0, 0}}, {"distance", {3, 0, 0, 0}}, {"reach", {3, 0, 0, 0}}, {"color", {1, 0, 0, 0}}}) {
		testing.expectf(t, program_parameter_set(&m.custom_params, program_parameter(pieces, v.name), v.value), "Pieces takes %s", v.name)
	}
	return m
}

// A program that moves vertices (Pieces) moves what the camera sees, and draws
// the motion of the frame its parameters move it in, and none in the next.
@(test)
material_program_moves_the_vertices_the_camera_and_the_motion_see :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pieces := program_find(r, "Pieces", .Surface)
	if !testing.expect(t, pieces != nil && pieces.vertex.declared, "the tests have the Pieces program, which moves vertices") {return}
	materials_set(r, {pieces_material(t, pieces, 0)})
	// One piece (uv1.x 0) whose pivot is the centre of its bounds (a grey color).
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {0.5, 0.5, 0.5}}}
	piece, added := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	if !testing.expect(t, added, r.error) {return}
	floor := ground_quad(r)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	instances := []Instance_Desc{
		{object_id = 1, mesh = floor, transform = scale_matrix(20), tint = {1, 1, 1}},
		{object_id = 2, mesh = piece, transform = placed(1, 1), material = 1, tint = {1, 1, 1}},
	}
	above := Camera{position = {1.5, 6, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for progress in ([]f64{0, 1}) {
		materials_set(r, {pieces_material(t, pieces, progress)})
		scene_given(r, instances, nil, sun, {})
		there, away := Vec3{3, 1, 0}, Vec3{0, 1, 0}
		if progress == 1 {there, away = away, there}
		frames(t, &f, above, 2)
		seen, left := read_albedo(t, &f, above, there), read_albedo(t, &f, above, away)
		// The pivot in its vertex color (grey) tints its red.
		testing.expectf(t, seen.r > 100 && seen.g < 30 && seen.b < 30, "progress %v: the camera sees the piece where its program put it: %v", progress, seen)
		testing.expectf(t, near_bytes(left, {255, 255, 255, 0}, 3), "progress %v: and the floor where it is not: %v", progress, left)
	}
	// Half way the piece is at 3 * 0.5^3 along X: the frame it moves in draws
	// it coming from 3, the next one at rest.
	materials_set(r, {pieces_material(t, pieces, 0)})
	scene_given(r, instances, nil, sun, {})
	frames(t, &f, above, 3)
	materials_update(r, {pieces_material(t, pieces, 0.5)}, {1})
	frames(t, &f, above, 1)
	now := Vec3{3 * 0.125, 1, 0}
	half := read_albedo(t, &f, above, now)
	testing.expectf(t, half.r > 100 && half.g < 30 && half.b < 30, "the piece is half way: %v", half)
	moving := target_at(t, &f, r.targets.motion, above, now)
	// From 3 to 0.375 m along X, 5 m under a camera of 60 degrees: 0.45 of the image.
	testing.expectf(t, moving.x > 0.3 && moving.x < 0.6 && abs(moving.y) < 0.02, "the pixel comes from where the piece was: %v", moving)
	frames(t, &f, above, 1)
	still := target_at(t, &f, r.targets.motion, above, now)
	testing.expectf(t, abs(still.x) < 0.01 && abs(still.y) < 0.01, "a piece that stopped draws no motion: %v", still)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Color on screen at a world position, after a few frames.
@(private = "file")
screen_color :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> [3]f32 {
	r := f.renderer
	frames(t, f, camera, 3)
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return {}}
	defer delete(pixels)
	p := target_pixel(r, camera, world, true)
	i := (p.y * w + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

@(private = "file")
placed :: proc(scale: f32, height: f32) -> Mat4 {
	m := scale_matrix(scale)
	m[1, 3] = height
	return m
}

// The mask map of a masked material cuts it: the
// alpha of its base color map, or a mask map of its own, read at the uv set
// the map names, with or without a program that shades it; the program never
// decides it.
@(test)
material_mask_cuts_holes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The left half of the image is solid and the right half is a hole.
	SIZE :: 8
	image: [SIZE * SIZE * 4]u8
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			at := (y * SIZE + x) * 4
			image[at], image[at + 1], image[at + 2] = 255, 255, 255
			image[at + 3] = 255 if x < SIZE / 2 else 0
		}
	}
	texture, added := texture_add(r, {pixels = image[:], width = SIZE, height = SIZE, srgb = true, alpha_coverage = 0.5, name = "half"})
	testing.expect(t, added, r.error)
	cutout := DEFAULT_MATERIAL
	cutout.base_color = {1, 0, 0}
	cutout.alpha_mode = .Mask
	cutout.textures[.Base_Color] = texture
	quad := ground_quad(r)
	// UV1 varies across the triangle while UV0 always selects the solid half.
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, uv = {0.25, 0.25}, uv1 = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	secondary, added_mesh := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	testing.expect(t, added_mesh, r.error)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	instances := []Instance_Desc{
		{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = placed(2, 1), material = 1, tint = {1, 1, 1}},
	}
	above := Camera{position = {0, 4, 0}, forward = {0, -4, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	// The Grid program gives every point the alpha of the default material: it would cover the hole.
	Mask_Case :: struct {name: string, own, programmed: bool, mesh: Mesh_Handle, uv_set: u32}
	mask_cases := [?]Mask_Case{{"base color UV0", false, false, quad, 0}, {"base color UV1", false, false, secondary, 1}, {"mask map and program UV0", true, true, quad, 0}, {"mask map and program UV1", true, true, secondary, 1}}
	for c in mask_cases {
		masked := cutout
		masked.alpha_mode, masked.opacity = .Mask, 1
		masked.textures[.Base_Color], masked.textures[.Mask] = (0 if c.own else texture), (texture if c.own else 0)
		masked.maps.base_color.uv_set, masked.maps.mask.uv_set = c.uv_set, c.uv_set
		if c.programmed {masked.program_id, masked.custom_params = grid.id, program_defaults(grid)}
		materials_set(r, {masked})
		instances[1].mesh = c.mesh
		scene_given(r, instances, nil, sun, {})
		frames(t, &f, above, 2)
		testing.expectf(t, !near_bytes(read_albedo(t, &f, above, {-0.5, 1, 0}), {255, 255, 255, 0}, 3), "%s: the solid half is drawn", c.name)
		testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 255, 255, 0}, 3), "%s: the floor shows through the hole", c.name)
		testing.expect(t, r.scene.instances[1].meta.w & INSTANCE_FLAG_ALPHA_TESTED != 0 && r.scene.instances[0].meta.w & INSTANCE_FLAG_ALPHA_TESTED == 0, "only the masked instance asks its material")
	}
	// A masked material without a base map reads only its uniform opacity.
	instances[1].mesh = quad
	scene_given(r, instances, nil, sun, {})
	cutout.alpha_mode, cutout.textures[.Base_Color] = .Mask, 0
	for open in ([]bool{false, true}) {
		cutout.opacity = 0 if open else 1
		materials_set(r, {cutout})
		frames(t, &f, above, 2)
		testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 255, 255, 0} if open else {255, 0, 0, 0}, 3), "a uniform mask, open %v", open)
	}
	// A material that turns opaque fills its holes and stops asking.
	cutout.alpha_mode = .Opaque
	materials_set(r, {cutout})
	frames(t, &f, above, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 0, 0, 0}, 3), "an opaque material has no holes: %v", read_albedo(t, &f, above, {0.5, 1, 0}))
	testing.expect(t, r.scene.instances[1].meta.w & INSTANCE_FLAG_ALPHA_TESTED == 0)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_selection_mask_respects_surface_alpha :: proc(t:^testing.T) {
    f:Fixture
    settings:=material_settings();
    if !fixture_init(t,&f,96,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    image:[8*8*4]u8
    for y in 0..<8 {for x in 0..<8 {
        at:=(y*8+x)*4
        image[at]=255;image[at+1]=255;image[at+2]=255;image[at+3]=255 if x<4 else 0
    }}
    texture,added:=texture_add(r,{pixels=image[:],width=8,height=8,srgb=true,alpha_coverage=0.5,name="selection cutout"})
    testing.expect(t,added,r.error)
    cutout:=DEFAULT_MATERIAL;cutout.base_color={0.1,0.1,0.1};cutout.alpha_mode=.Mask;cutout.textures[.Base_Color]=texture
    materials_set(r,{cutout})
    mesh:=ground_quad(r)
    scene_given(r,{{object_id=1,mesh=mesh,transform=Mat4(1),material=1,tint={1,1,1},highlight=1}},nil,{},{background={0,0,0},use_background=true})
    testing.expect(t,renderer_set_highlight_style(r,{colors={0={0,1,0,1}},fill={0=1},width=2}))
    camera:=Camera{position={0,4,0},forward={0,-4,0},up={0,0,-1},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    // Probe inside each texture half, away from the quad silhouette where
    // bilinear Retina reconstruction intentionally softens partial coverage.
    solid:=screen_color(t,&f,camera,{-0.25,0,0});hole:=screen_color(t,&f,camera,{0.25,0,0})
    testing.expectf(t,solid.g>200 && hole.g<20,"Selection follows the visible cutout: solid%v hole%v",solid,hole)
    reference_mask:[96*64*2]f32
    testing.expect(t,golden_read_texture(f.device,r.targets.highlight,mem.slice_data_cast([]u8,reference_mask[:])))
    // Preserve the same 96x64 logical-point mask while TAA reconstructs a
    // Retina drawable from both internal resolutions. Compare mask coverage,
    // independently of the scene lighting/history beneath the editor coat.
    renderer_resize(r,192,128,2,2)
    for lines in ([]u32{32,64}) {
        settings.resolution=lines;settings.taa=true
        testing.expect(t,renderer_apply_settings(r,settings),r.error)
        solid_scaled:=screen_color(t,&f,camera,{-0.25,0,0})
        hole_scaled:=screen_color(t,&f,camera,{0.25,0,0})
        testing.expectf(t,solid_scaled.g>200 && hole_scaled.g<20,"Cutout remains covered/open under TAA and %v lines: solid%v hole%v",lines,solid_scaled,hole_scaled)
        testing.expect_value(t,r.targets.highlight_width,u32(96))
        testing.expect_value(t,r.targets.highlight_height,u32(64))
        mask:[96*64*2]f32
        testing.expect(t,golden_read_texture(f.device,r.targets.highlight,mem.slice_data_cast([]u8,mask[:])))
        changed:=0
        for pixel in 0..<96*64 {if mask[pixel*2]!=reference_mask[pixel*2] {changed+=1}}
        testing.expectf(t,changed==0,"Logical-point alpha coverage is identical across Retina/TAA/downscale: %d changed texels at %v lines",changed,lines)
    }
    cutout.alpha_mode=.Opaque;materials_set(r,{cutout})
    filled:=screen_color(t,&f,camera,{0.25,0,0})
    testing.expect(t,filled.g>200,"Opaque surfaces ignore texture alpha")
    cutout.alpha_mode=.Blend;cutout.opacity=0;materials_set(r,{cutout})
    empty:=screen_color(t,&f,camera,{-0.25,0,0})
    testing.expect(t,empty.g<20,"Fully transparent surfaces add no selection silhouette")
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(test)
material_mask_keeps_its_coverage_far_away :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Leaves: the alpha of every texel is random, and 40% of them reach the
	// cutoff. Averages of a few texels gather around one half, below it.
	SIZE :: 64
	image := make([]u8, SIZE * SIZE * 4)
	defer delete(image)
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			at := (y * SIZE + x) * 4
			image[at], image[at + 1], image[at + 2] = 255, 255, 255
			h := u32(x) * 374761393 + u32(y) * 668265263
			h = (h ~ (h >> 13)) * 1274126177
			image[at + 3] = u8(h >> 24)
		}
	}
	plain, ok1 := texture_add(r, {pixels = image, width = SIZE, height = SIZE, srgb = true, name = "fence"})
	kept, ok2 := texture_add(r, {pixels = image, width = SIZE, height = SIZE, srgb = true, alpha_coverage = 0.6, name = "fence with coverage"})
	testing.expect(t, ok1 && ok2, r.error)
	fence := DEFAULT_MATERIAL
	fence.base_color = {1, 0, 0}
	fence.alpha_mode = .Mask
	fence.alpha_cutoff = 0.6
	fence.textures[.Base_Color] = plain
	with_coverage := fence
	with_coverage.textures[.Base_Color] = kept
	materials_set(r, {fence, with_coverage})
	quad := ground_quad(r)
	far := Camera{position = {0, 6, 0}, forward = {0, -6, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	covered :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, camera: Camera, material: Material_Handle) -> int {
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}},
			{object_id = 2, mesh = quad, transform = placed(2, 1), material = material, tint = {1, 1, 1}},
		}
		scene_given(r, instances, nil, {}, {})
		frames(t, f, camera, 2)
		rhi.device_wait_idle(f.device)
		pixels := make([]u8, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
		albedo_drawn(t, f.device, r, pixels)
		red := 0
		for i := 0; i < len(pixels); i += 4 {if pixels[i] > 200 && pixels[i + 1] < 60 {red += 1}}
		return red
	}
	// The quad is about 22 pixels across, so each pixel reads a level of a few texels.
	without := covered(t, &f, quad, far, 1)
	with := covered(t, &f, quad, far, 2)
	testing.expectf(t, without < 60, "averaged leaves fall below their cutoff and thin out: %d of 484 pixels", without)
	testing.expectf(t, with > 2 * without && with > 110 && with < 300, "with their coverage kept about 40%% of them stay: %d of 484 pixels", with)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
uniform_instance_color_overrides_vertex_colors_in_raster :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    vertices:=[4]Mesh_Vertex{
        {position={-0.5,0,-0.5},normal={0,1,0},color={1,0,0}},
        {position={0.5,0,-0.5},normal={0,1,0},color={1,0,0}},
        {position={0.5,0,0.5},normal={0,1,0},color={1,0,0}},
        {position={-0.5,0,0.5},normal={0,1,0},color={1,0,0}},
    }
    mesh,ok:=mesh_add(r,vertices[:],[]u32{0,2,1,0,3,2})
    testing.expect(t,ok);if !ok {return}
    source:=Instance_Desc{object_id=11,mesh=mesh,transform=Mat4(1),tint={1,1,1}}
    scene_given(r,{source},nil,{}, {})
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,near_bytes(read_albedo(t,&f,OVERHEAD,{}),{255,0,0,0},2),"The source retains its authored vertex color")
    source.uniform_color=true
    scene_given(r,{source},nil,{}, {})
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,near_bytes(read_albedo(t,&f,OVERHEAD,{}),{255,255,255,0},2),"Uniform white overrides red mesh vertices")
    source.tint={0,1,0}
    scene_given(r,{source},nil,{}, {})
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,near_bytes(read_albedo(t,&f,OVERHEAD,{}),{0,255,0,0},2),"Uniform appearance keeps the instance tint")

    glass:=DEFAULT_MATERIAL;glass.alpha_mode=.Blend;glass.opacity=0.5
    materials_set(r,{glass})
    floor:=Instance_Desc{object_id=12,mesh=ground_quad(r),transform=scale_matrix(20),tint={1,1,1}}
    source.transform=placed(2,1);source.material=1;source.tint={1,1,1}
    camera:=OVERHEAD;camera.position.y=5
    sun:=Sun_Desc{direction={0,1,0},color={1,1,1},illuminance=1 * math.PI,enabled=true,indirect=1,scattering=1}
    scene_given(r,{floor,source},nil,sun,{})
    frames(t, &f,camera,2)
    visible:=screen_color(t,&f,camera,{0,1,0})
    testing.expectf(t,abs(visible.r-visible.g)<2 && abs(visible.r-visible.b)<2,"Blended raster uses the same uniform white appearance: %v",visible)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// Every level of a square BC1 texture of one color, the way a cooked
// texture arrives: 200,100,50 in 5:6:5 on both endpoints.
@(private = "file")
flat_blocks :: proc(size: int) -> (data: Texture_Data) {
	data.format, data.width, data.height = .BC1_Srgb, size, size
	for side := size; ; side = max(side / 2, 1) {
		blocks := (side + 3) / 4
		level := make([]u8, blocks * blocks * 8)
		for i := 0; i < len(level); i += 8 {level[i], level[i + 1], level[i + 2], level[i + 3] = 0x26, 0xc3, 0x26, 0xc3}
		append(&data.levels, level)
		if side == 1 {break}
	}
	return
}

@(test)
block_textures_and_the_pool_bound_memory :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.texture_pool_megabytes = 1
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	if !rhi.device_info(f.device).features.texture_bc {return}
	testing.expect(t, texture_limits(r).blocks, "the device samples blocks and the setting is on")
	SIZE :: 256
	data := flat_blocks(SIZE)
	defer texture_data_destroy(&data)
	texture, added := texture_add_data(r, data, "compressed")
	testing.expect(t, added, r.error)
	testing.expect_value(t, rhi.texture_desc(f.device, r.textures.textures[0]).format, rhi.Format.BC1_Srgb)
	// An eighth of the 349,524 bytes the levels take as RGBA8, plus the
	// blocks the levels smaller than four texels still fill.
	testing.expect_value(t, r.textures.bytes, u64(43704))
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	// What is drawn is the color of the blocks: 24, 25 and 6 widened to 8 bits.
	for point in ([]Vec3{{-0.2, 0, -0.05}, {0.3, 0, 0.45}}) {
		shown := read_albedo(t, &f, OVERHEAD, point)
		testing.expectf(t, abs(shown.r - 198) <= 2 && abs(shown.g - 101) <= 2 && abs(shown.b - 49) <= 2, "at %v the compressed texture shows %v", point, shown)
	}

	// A megabyte of pool: each texture loads with the levels that still fit.
	big := flat_blocks(1024)
	defer texture_data_destroy(&big)
	widths := [3]u32{1024, 512, 256}
	for i in 0 ..< 3 {
		_, ok := texture_add_data(r, big, "big")
		testing.expect(t, ok, r.error)
		desc := rhi.texture_desc(f.device, r.textures.textures[i + 1])
		testing.expectf(t, desc.width == widths[i], "texture %d of the pool is %d wide", i, desc.width)
	}
	testing.expect(t, r.textures.bytes <= 1024 * 1024 + 4096 && r.textures.reduced == 2, "the pool holds what the setting allows")
	// An image made while running is never compressed here.
	image: [8 * 8 * 4]u8
	_, ok := texture_add(r, {pixels = image[:], width = 8, height = 8, srgb = true, name = "plain"})
	testing.expect(t, ok, r.error)
	testing.expect_value(t, rhi.texture_desc(f.device, r.textures.textures[4]).format, rhi.Format.RGBA8_Srgb)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_slots_instance_palette_preserves_triangle_partition_and_geometry :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,128,128,material_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    red,green,blue:=DEFAULT_MATERIAL,DEFAULT_MATERIAL,DEFAULT_MATERIAL
    red.base_color={1,0,0};green.base_color={0,1,0};blue.base_color={0,0,1}
    materials_set(r,{red,green,blue})
    points:=[6]Vec3{{-.5,0,-.5},{.5,0,.5},{.5,0,-.5},{-.5,0,-.5},{-.5,0,.5},{.5,0,.5}}
    vertices:[6]Mesh_Vertex
    for p,i in points {vertices[i]={position=p,normal={0,1,0},color={1,1,1},material=Material_Handle(1 if i<3 else 2),slot=u32(1 if i<3 else 2)}}
    indices:=[6]u32{0,1,2,3,4,5}
    mesh,ok:=mesh_add(r,vertices[:],indices[:]);testing.expect(t,ok)
    desc:=Instance_Desc{object_id=1,mesh=mesh,transform=Mat4(1),tint={1,1,1}}
    desc.slot_materials[1]=4 // row 3, blue; source slot 1 stays red
    scene_given(r,{desc},nil,{},{})
    testing.expect(t,renderer_frame(f.renderer, {camera = OVERHEAD}),r.error)
    a:=read_albedo(t,&f,OVERHEAD,{.25,0,-.25})
    b:=read_albedo(t,&f,OVERHEAD,{-.25,0,.25})
    testing.expect(t,a[0]>230 && a[1]<10 && a[2]<10,"Unassigned triangles retain source material")
    testing.expect(t,b[2]>230 && b[0]<10 && b[1]<10,"Only triangles belonging to the assigned source slot change")
    geometry_meshes:=len(r.scene.meshes)
    desc.slot_materials={};desc.material=3
    scene_given(r,{desc},nil,{},{})
    testing.expect(t,renderer_frame(f.renderer, {camera = OVERHEAD}),r.error)
    a=read_albedo(t,&f,OVERHEAD,{.25,0,-.25});b=read_albedo(t,&f,OVERHEAD,{-.25,0,.25})
    testing.expect(t,a[2]>230 && b[2]>230,"A global assignment preserves the previous whole mesh behavior")
    testing.expect(t,len(r.scene.meshes)==geometry_meshes,"Palette changes reuse the registered geometry")
    // A mesh of twelve slots, a triangle each, red: the instance shows blue in its last slot alone, and a tint over all.
    SLOTS :: 12
    W :: f32(0.08)
    strip:[SLOTS*3]Mesh_Vertex
    strip_indices:[SLOTS*3]u32
    for k in 0..<SLOTS {
        x:=f32(k)*W-0.48
        for p,c in ([3]Vec3{{x,0,0},{x+W,0,W},{x+W,0,0}}) {
            strip[k*3+c]={position=p,normal={0,1,0},color={1,1,1},material=1,slot=u32(k+1)}
            strip_indices[k*3+c]=u32(k*3+c)
        }
    }
    many,made:=mesh_add(r,strip[:],strip_indices[:]);testing.expect(t,made,r.error)
    wide:=Instance_Desc{object_id=2,mesh=many,transform=Mat4(1),tint={1,1,1}}
    wide.slot_materials[SLOTS-1]=4
    scene_given(r,{wide},nil,{},{})
    testing.expect(t,renderer_frame(f.renderer, {camera = OVERHEAD}),r.error)
    at :: proc(k:int) -> Vec3 {return {f32(k)*W-0.48+W*2/3,0,W/3}}
    a=read_albedo(t,&f,OVERHEAD,at(SLOTS-2));b=read_albedo(t,&f,OVERHEAD,at(SLOTS-1))
    testing.expectf(t,a[0]>230 && a[2]<10 && b[2]>230 && b[0]<10,"The twelfth slot alone shows the row its instance gives it: %v, %v",a,b)
    wide.tint={0.5,0.5,0.5}
    scene_given(r,{wide},nil,{},{})
    testing.expect(t,renderer_frame(f.renderer, {camera = OVERHEAD}),r.error)
    a=read_albedo(t,&f,OVERHEAD,at(0));b=read_albedo(t,&f,OVERHEAD,at(SLOTS-1))
    testing.expectf(t,a[0]>150 && a[0]<220 && a[2]<10 && b[2]>150 && b[2]<220 && b[0]<10,"Its tint, in the pool with its slots, multiplies both: %v, %v",a,b)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// This checks map binding interpretation on the GPU, rather than only the JSON catalog.
@(test)
material_independent_uv1_bindings_rotation_and_specular_reach_gbuffer :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    SIZE :: 32
    pixels:[SIZE*SIZE*4]u8
    for y in 0..<SIZE do for x in 0..<SIZE {
        at:=(y*SIZE+x)*4
        pixels[at]=255 if x<SIZE/2 else 0
        pixels[at+2]=0 if x<SIZE/2 else 255
        pixels[at+3]=255
    }
    texture,added:=texture_add(r,{pixels=pixels[:],width=SIZE,height=SIZE,srgb=true,name="per-map halves"})
    testing.expect(t,added,r.error)
    material:=DEFAULT_MATERIAL
    material.textures[.Base_Color]=texture
    material.textures[.Emission]=texture
    material.emission={1,1,1}
    material.maps.base_color.uv_set=1
    material.specular_factor=0.5
    material.specular_color={0.5,1,0.25}
    materials_set(r,{material})
    corners:=[4]Vec3{{-0.5,0,-0.5},{0.5,0,-0.5},{0.5,0,0.5},{-0.5,0,0.5}}
    vertices:[4]Mesh_Vertex
    for p,i in corners {vertices[i]={position=p,normal={0,1,0},uv={0.25,0.5},uv1={p.x+0.5,p.z+0.5},color={1,1,1},material=1}}
    mesh,ok:=mesh_add(r,vertices[:],[]u32{0,2,1,0,3,2})
    testing.expect(t,ok,r.error)
    scene_given(r,{{object_id=1,mesh=mesh,transform=Mat4(1),tint={1,1,1}}},nil,{},{})
    frames(t, &f,OVERHEAD,2)
    at:=Vec3{0.25,0,-0.25}
    testing.expectf(t,near_bytes(read_albedo(t,&f,OVERHEAD,at),{0,0,255,0},4),"Base color selects UV1: %v",read_albedo(t,&f,OVERHEAD,at))
    read_half_target :: proc(t:^testing.T,f:^Fixture,target:rhi.Texture,world:Vec3)->Vec4 {
        rhi.device_wait_idle(f.device)
        values:=make([]f16,int(f.renderer.targets.width*f.renderer.targets.height)*4,context.temp_allocator)
        testing.expect(t,golden_read_texture(f.device,target,mem.slice_data_cast([]u8,values)),rhi.device_error(f.device))
        p:=target_pixel(f.renderer,OVERHEAD,world)
        offset:=(p.y*int(f.renderer.targets.width)+p.x)*4
        return {f32(values[offset]),f32(values[offset+1]),f32(values[offset+2]),f32(values[offset+3])}
    }
    testing.expect(t,renderer_frame(r,{camera=OVERHEAD,inspection={mode=.Emission}}),r.error)
    emission:=read_half_target(t,&f,r.targets.image,at)
    testing.expectf(t,emission.x>0.95 && emission.z<0.01,"Emission uses its independent UV0, not the base color map's UV1: %v",emission)
    material.maps.base_color.rotation=3.14159265359
    material.maps.base_color.offset={1,1}
    materials_set(r,{material})
    frames(t, &f,OVERHEAD,2)
    testing.expectf(t,near_bytes(read_albedo(t,&f,OVERHEAD,at),{255,0,0,0},4),"Only the base map rotates by pi: %v",read_albedo(t,&f,OVERHEAD,at))
    testing.expect(t,renderer_frame(r,{camera=OVERHEAD,inspection={mode=.Emission}}),r.error)
    emission=read_half_target(t,&f,r.targets.image,at)
    testing.expect(t,emission.x>0.95 && emission.z<0.01,"Other map transforms remain unchanged")
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// ---------------------------------------------------------------- layers

// A half-float target at the pixel that shows a world point.
@(private = "file")
target_at :: proc(t:^testing.T,f:^Fixture,target:rhi.Texture,camera:Camera,world:Vec3) -> Vec3 {
    r:=f.renderer
    rhi.device_wait_idle(f.device)
    channels:=rhi.format_size(rhi.texture_desc(f.device,target).format)/size_of(f16)
    values:=make([]f16,int(r.targets.width*r.targets.height)*channels,context.temp_allocator)
    testing.expect(t,golden_read_texture(f.device,target,mem.slice_data_cast([]u8,values)),rhi.device_error(f.device))
    p:=target_pixel(r,camera,world)
    at:=(p.y*int(r.targets.width)+p.x)*channels
    return {f32(values[at]),f32(values[at+1]),f32(values[at+2]) if channels>2 else 0}
}

// Two halves of a quad share their uvs mirrored across x = 0, as a baker lays
// out a symmetric model. With MikkTSpace tangents a map that tilts up the
// image tilts both halves alike, and one that tilts along u mirrors.
// A material that is not two-sided loses the back faces of an open sheet and
// of a closed box; a two-sided one keeps them, lit by a normal turned to the
// viewer. An instance that mirrors its mesh still shows its front.
@(test)
material_back_faces_show_only_where_the_material_is_two_sided :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	two := DEFAULT_MATERIAL
	two.two_sided = true
	materials_set(r, {DEFAULT_MATERIAL, two})
	sheet := ground_quad(r)
	// A box around the origin, its faces wound counter-clockwise from outside.
	box_vertices: [24]Mesh_Vertex
	box_indices: [36]u32
	for n, face in ([6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		for c, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {box_vertices[face * 4 + i] = {position = c * 2, normal = n, tangent = {u.x, u.y, u.z, 1}, color = {1, 1, 1}}}
		base := u32(face * 4)
		for q, i in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {box_indices[face * 6 + i] = q}
	}
	box, added := mesh_add(r, box_vertices[:], box_indices[:])
	if !testing.expect(t, added, r.error) {return}
	UNDER :: Camera{position = {0, -2, 0}, forward = {0, 2, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	INSIDE :: Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	Case :: struct {name: string, mesh: Mesh_Handle, material: Material_Handle, scale: Vec3, camera: Camera, at: Vec3, seen: bool}
	cases := [?]Case{
		{"an open sheet from its front", sheet, 1, {1, 1, 1}, OVERHEAD, {0.2, 0, 0.1}, true},
		{"an open sheet from behind", sheet, 1, {1, 1, 1}, UNDER, {0.2, 0, 0.1}, false},
		{"a two-sided sheet from behind", sheet, 2, {1, 1, 1}, UNDER, {0.2, 0, 0.1}, true},
		{"a sheet mirrored along x from its front", sheet, 1, {-1, 1, 1}, OVERHEAD, {0.2, 0, 0.1}, true},
		{"a sheet mirrored upside down from below, its front", sheet, 1, {1, -1, 1}, UNDER, {0.2, 0, 0.1}, true},
		{"a sheet mirrored upside down from above, its back", sheet, 1, {1, -1, 1}, OVERHEAD, {0.2, 0, 0.1}, false},
		{"a closed box from inside", box, 1, {1, 1, 1}, INSIDE, {0.3, 0.2, -2}, false},
		{"a two-sided box from inside", box, 2, {1, 1, 1}, INSIDE, {0.3, 0.2, -2}, true},
	}
	for c in cases {
		transform := Mat4(1)
		transform[0, 0], transform[1, 1], transform[2, 2] = c.scale.x, c.scale.y, c.scale.z
		scene_given(r, {{object_id = 1, mesh = c.mesh, transform = transform, material = c.material, tint = {1, 1, 1}}}, nil, {}, {})
		frames(t, &f, c.camera, 2)
		depth := read_depth(t, &f, c.camera, c.at)
		testing.expectf(t, (depth > 0) == c.seen, "%s: seen %v, depth %v", c.name, c.seen, depth)
		if !c.seen || depth <= 0 {continue}
		n := read_normal(t, &f, c.camera, c.at)
		toward := linalg.normalize(c.camera.position - c.at)
		testing.expectf(t, linalg.dot(n.xyz, toward) > 0.3, "%s: its normal faces the viewer, %v", c.name, n.xyz)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_mirrored_uvs_share_their_bitangent :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    right:=[4]u8{191,128,238,255}
    up:=[4]u8{128,191,238,255}
    right_texture,ok1:=texture_add(r,{pixels=right[:],width=1,height=1,normal_map=true,name="tilt right"})
    up_texture,ok2:=texture_add(r,{pixels=up[:],width=1,height=1,normal_map=true,name="tilt up"})
    testing.expect(t,ok1 && ok2,r.error)
    tilt_right,tilt_up:=DEFAULT_MATERIAL,DEFAULT_MATERIAL
    tilt_right.textures[.Normal]=right_texture
    tilt_up.textures[.Normal]=up_texture
    materials_set(r,{tilt_right,tilt_up})
    // u grows away from the seam on both halves; v grows with +Z.
    positions:=[?]Vec3{{-1,0,-0.5},{0,0,-0.5},{0,0,0.5},{-1,0,0.5},{1,0,-0.5},{1,0,0.5}}
    uvs:=[?]Vec2{{0,0},{1,0},{1,1},{0,1},{0,0},{0,1}}
    indices:=[?]u32{0,2,1,0,3,2,1,2,5,1,5,4}
    normals:[len(positions)]Vec3
    for &n in normals {n={0,1,0}}
    tangents:[len(indices)]Vec4
    testing.expect(t,geom.corner_tangents(positions[:],normals[:],uvs[:],indices[:],tangents[:]),"MikkTSpace makes the tangents")
    vertices:[len(indices)]Mesh_Vertex
    corners:[len(indices)]u32
    for index,at in indices {
        vertices[at]={position=positions[index],normal={0,1,0},uv=uvs[index],uv1=uvs[index],color={1,1,1},tangent=tangents[at]}
        corners[at]=u32(at)
    }
    mesh,added:=mesh_add(r,vertices[:],corners[:])
    testing.expect(t,added,r.error)
    // Scaled: the tangent in the world keeps the length of the normal.
    left_half,right_half:=Vec3{-0.8,0,0.2},Vec3{0.8,0,0.2}
    scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(2),material=2,tint={1,1,1}}},nil,{},{})
    frames(t, &f,OVERHEAD,2)
    for at in ([2]Vec3{left_half,right_half}) {
        n:=read_normal(t,&f,OVERHEAD,at)
        testing.expectf(t,abs(n.x)<0.03 && abs(n.y-0.866)<0.03 && abs(n.z+0.5)<0.03,"+Y of the map is up the image on both halves, at %v: %v",at,n.xyz)
    }
    scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(2),material=1,tint={1,1,1}}},nil,{},{})
    frames(t, &f,OVERHEAD,2)
    left,mirrored:=read_normal(t,&f,OVERHEAD,left_half),read_normal(t,&f,OVERHEAD,right_half)
    testing.expectf(t,abs(left.x-0.5)<0.03 && abs(mirrored.x+0.5)<0.03 && abs(left.z)<0.03 && abs(mirrored.z)<0.03,"+X of the map follows u: %v and %v",left.xyz,mirrored.xyz)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}


// The colors two instances of one mesh are given are drawn over it at every
// level of detail the view chooses, each instance with its own.
@(test)
gpu_instances_of_one_mesh_draw_their_own_colors_at_every_level :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	CELLS :: 48
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..= CELLS {for x in 0 ..= CELLS {
		u, v := f32(x) / CELLS, f32(z) / CELLS
		p := Vec3{(u - 0.5) * 0.8, 0.05 * math.sin(f32(x) * 0.7) * math.cos(f32(z) * 0.5), (v - 0.5) * 0.8}
		append(&vertices, asset.Vertex{position = p, normal = mm.normal_pack({0, 1, 0}), uv = {u, v}, color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1)})
	}}
	for z in 0 ..< u32(CELLS) {for x in 0 ..< u32(CELLS) {
		a := z * (CELLS + 1) + x
		append(&indices, a, a + CELLS + 1, a + 1, a + 1, a + CELLS + 1, a + CELLS + 2)
	}}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_chains_make({vertices = vertices[:]}, indices[:],true, &g, context.temp_allocator)) {return}
	materials_set(r, {DEFAULT_MATERIAL})
	mesh, added := mesh_add_geometry(r, g, {1})
	if !testing.expect(t, added && r.scene.meshes[mesh].level_count > 1, "a mesh of levels") {return}
	count := r.scene.meshes[mesh].vertex_count
	red := make([]u32, count, context.temp_allocator)
	blue := make([]u32, count, context.temp_allocator)
	for &color in red {color = 0xff0000ff}
	for &color in blue {color = 0xffff0000}
	reds, made_red := colors_load(r, red)
	blues, made_blue := colors_load(r, blue)
	if !testing.expect(t, made_red && made_blue) {return}
	left, right := Mat4(1), Mat4(1)
	left[0, 3], right[0, 3] = -0.5, 0.5
	scene_given(r, {{object_id = 1, mesh = mesh, transform = left, tint = 1}, {object_id = 2, mesh = mesh, transform = right, tint = 1}}, nil, {}, {})
	testing.expect(t, scene_set_instance_colors(r, 0, reds) && scene_set_instance_colors(r, 1, blues))
	drawn: [2]u32
	// Every level at 0 pixels of error, the coarsest at 100.
	for error, at in ([2]f32{0, 100}) {
		settings := r.settings
		settings.geometry_detail = error
		testing.expect(t, renderer_apply_settings(r, settings))
		frames(t, &f, OVERHEAD, 4)
		drawn[at] = r.stats.triangles_drawn
		testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.5, 0, 0}), {255, 0, 0, 0}, 3), "the left instance shows its red at %v pixels: %v", error, read_albedo(t, &f, OVERHEAD, {-0.5, 0, 0}))
		testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {0.5, 0, 0}), {0, 0, 255, 0}, 3), "the right instance shows its blue at %v pixels: %v", error, read_albedo(t, &f, OVERHEAD, {0.5, 0, 0}))
	}
	testing.expectf(t, drawn[1] < drawn[0], "a coarser level is drawn: %d triangles, %d at level 0", drawn[1], drawn[0])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// ---------------------------------------------------------------- subsurface

// ---------------------------------------------------------------- stylized

// The yellow ground with red lines every metre that the chunks of the tests
// show, by its program, over a blue row; and what stands on it, which glows
// with the color of the ground under it, or blue where the ground keeps none.
@(private = "file")
ground_materials :: proc(t: ^testing.T, r: ^Renderer) -> bool {
	grid, grounded := program_find(r, "Grid", .Surface), program_find(r, "Grounded", .Surface)
	if !testing.expect(t, grid != nil && grounded != nil, "the tests have the Grid and Grounded programs") {return false}
	soil, grass := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	soil.base_color = {0, 0, 1}
	soil.program_id = grid.id
	soil.custom_params = program_defaults(grid)
	testing.expect(t, program_parameter_set(&soil.custom_params, program_parameter(grid, "color"), {0.9, 0.9, 0.05, 0}))
	testing.expect(t, program_parameter_set(&soil.custom_params, program_parameter(grid, "line_color"), {0.9, 0.05, 0.05, 0}))
	grass.program_id = grounded.id
	grass.custom_params = program_defaults(grounded)
	materials_set(r, {soil, grass})
	return true
}

// A square of `size` metres on the ground whose lowest corner is at low.
@(private = "file")
ground_square :: proc(low: [2]f32, size, height: f32) -> Mat4 {
	m := scale_matrix(size)
	m[0, 3], m[1, 3], m[2, 3] = low.x + size / 2, height, low.y + size / 2
	return m
}

@(private = "file")
ground_texels :: proc(t: ^testing.T, f: ^Fixture, slot: int) -> [][4]u8 {
	texels := make([][4]u8, GROUND_TEXELS * GROUND_TEXELS, context.temp_allocator)
	rhi.device_wait_idle(f.device)
	testing.expect(t, rhi.texture_read(f.device, f.renderer.ground.slots[slot].texture, ([^]u8)(raw_data(texels))[:len(texels) * 4]), rhi.device_error(f.device))
	return texels
}

// The texel of a sample of a chunk holds the ground at that sample: a line of
// the ground every ten samples falls on every tenth texel, and two chunks hold
// the same along the edge they share. Where the instance of a chunk has no
// ground the texels cover nothing. What reads the color takes the ground under
// it over a chunk, across the edge of two, and its fallback over a hole of one
// and where no chunk is.
@(test)
the_color_of_the_ground_is_baked_on_its_samples_and_read_with_a_fallback :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	if !fixture_init(t, &f, 64, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	if !ground_materials(t, r) {return}
	quad := ground_quad(r)
	SIZE :: f32(25.5) // a sample every 0.1 m
	// Two chunks side by side along x, and a third behind the first whose mesh is a quarter of it.
	chunks := [][2]f32{{0, 0}, {SIZE, 0}, {0, SIZE}}
	Spot :: struct {at: [2]f32, ground: bool}
	spots := []Spot{{{7.5, 7.5}, true}, {{SIZE + 7.5, 3.5}, true}, {{SIZE, 12.5}, true}, {{4.5, SIZE + 4.5}, true}, {{20.5, SIZE + 20.5}, false}, {{-9.5, -9.5}, false}}
	instances := make([dynamic]Instance_Desc, context.temp_allocator)
	for low, i in chunks {append(&instances, Instance_Desc{object_id = u64(i + 1), mesh = quad, transform = ground_square(low, SIZE / 2 if i == 2 else SIZE, 0), material = 1, tint = {1, 1, 1}})}
	for spot, i in spots {append(&instances, Instance_Desc{object_id = u64(i + 10), mesh = quad, transform = ground_square(spot.at - 0.2, 0.4, 0.5), material = 2, tint = {1, 1, 1}})}
	testing.expect(t, scene_given(r, instances[:], nil, {}, {}), r.error)
	for low, i in chunks {testing.expect(t, ground_chunk_set(r, 0, {instance = u32(i), low = low, size = SIZE, revision = 1}), r.error)}
	frames(t, &f, OVERHEAD, 6)
	g := &r.ground
	for slot, i in g.slots[:len(chunks)] {testing.expectf(t, slot.baked && !slot.stale, "chunk %d is baked: %v", i, slot)}
	first, beside, quarter := ground_texels(t, &f, 0), ground_texels(t, &f, 1), ground_texels(t, &f, 2)
	row := 5 * GROUND_TEXELS
	for k in 1 ..< 25 {
		on, off := first[row + 10 * k], first[row + 10 * k + 5]
		testing.expectf(t, int(on.g) + 20 < int(off.g) && on.a == 255 && off.a == 255, "sample %d is on a line and sample %d is not: %v, %v", 10 * k, 10 * k + 5, on, off)
	}
	for j in 0 ..< GROUND_TEXELS {
		a, b := first[j * GROUND_TEXELS + GROUND_TEXELS - 1], beside[j * GROUND_TEXELS]
		same := a.a == 255 && b.a == 255
		for channel in 0 ..< 3 {same &&= abs(int(a[channel]) - int(b[channel])) <= 2}
		if !testing.expectf(t, same, "row %d: the edge two chunks share holds %v in one and %v in the other", j, a, b) {break}
	}
	testing.expect_value(t, quarter[50 * GROUND_TEXELS + 50].a, 255)
	testing.expect_value(t, quarter[200 * GROUND_TEXELS + 200], [4]u8{})
	for spot in spots {
		camera := OVERHEAD
		camera.position = {spot.at.x, 2.5, spot.at.y}
		seen := screen_color(t, &f, camera, {spot.at.x, 0.5, spot.at.y})
		if spot.ground {
			testing.expectf(t, seen.g > 100 && seen.r > 100 && seen.b < 60, "over %v it shows the ground: %v", spot.at, seen)
		} else {
			testing.expectf(t, seen.b > 100 && seen.g < 40, "over %v it shows its fallback: %v", spot.at, seen)
		}
	}
	// A chunk let go reads as no ground from the next frame.
	testing.expect(t, ground_chunk_remove(r, 0, chunks[0]))
	camera := OVERHEAD
	camera.position = {7.5, 2.5, 7.5}
	seen := screen_color(t, &f, camera, {7.5, 0.5, 7.5})
	testing.expectf(t, seen.b > 100 && seen.g < 40, "over a chunk let go it shows its fallback: %v", seen)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// While the pipeline of a program is made, its points read as
// the rows of their materials: a chunk is not baked from them. It waits, and
// holds what its program gives once the pipeline is there.
@(test)
the_color_of_the_ground_waits_for_the_pipelines_of_its_programs :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), desc = {pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	program_graphics_destroy(r)
	if !ground_materials(t, r) {return}
	testing.expect(t, scene_given(r, {{object_id = 1, mesh = ground_quad(r), transform = ground_square({0, 0}, 25.5, 0), material = 1, tint = {1, 1, 1}}}, nil, {}, {}), r.error)
	testing.expect(t, ground_chunk_set(r, 0, {instance = 0, low = {0, 0}, size = 25.5, revision = 1}), r.error)
	testing.expect(t, renderer_frame(f.renderer, {camera = OVERHEAD}), r.error)
	slot := &r.ground.slots[0]
	testing.expectf(t, renderer_pipelines_pending(r) >= 1 && slot.stale && !slot.baked, "the chunk waits while %d pipelines are made: %v", renderer_pipelines_pending(r), slot^)
	for _ in 0 ..< 8 {
		if slot.baked {break}
		renderer_pipelines_wait(r)
		frames(t, &f, OVERHEAD, 2)
	}
	testing.expect(t, slot.baked && !slot.stale)
	texel := ground_texels(t, &f, 0)[125 * GROUND_TEXELS + 125]
	testing.expectf(t, texel.g > 150 && texel.b < 80 && texel.a == 255, "the chunk holds what its program gives, not its blue row: %v", texel)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
