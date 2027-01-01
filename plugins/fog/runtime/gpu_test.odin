package fog

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:path/filepath"
import "core:testing"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import "mirai:host"
import gpu "mirai:render"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// The passes of the plugin on the GPU, with the shaders of the engine and the
// stages of the plugin: a generation into .mirai/tmp of the engine, which the
// tests after the first find up to date.

@(private = "file")
ROOT :: #directory + "/../../.."

@(private = "file")
Gpu_Fixture :: struct {
	device:   ^rhi.Device,
	renderer: gpu.Renderer,
	assets:   host.Assets,
	app:      host.App,
	cube:     gpu.Mesh_Handle,
	state:    Fog_Gpu,
}

@(private = "file")
WIDTH :: 192
@(private = "file")
HEIGHT :: 128
// The cells of the media of the fixture: 8 px, a column and a slice fine
// enough for shafts, notches and wisps across its small view.
@(private = "file")
MEDIA :: gpu.Media_Quality{pixels = 8, slices = 64, far_slices = 32, megabytes = 64}

@(private = "file")
gpu_fixture_init :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> bool {
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	// mirai test generates them: cook is not shipped, and the game compiles its test files.
	output := fmt.tprintf("%s/.mirai/test-shaders/fog", root)
	loaded, problem := gpu.shader_assets_load(output)
	if !testing.expect(t, problem == "", problem) {return false}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return false
	}
	f.device = device
	settings := gpu.DEFAULT_SETTINGS
	settings.taa = false
	settings.probe_budget = 4096
	settings.probe_rays = 64
	settings.probe_grid, settings.probe_cascades = 8, 2
	settings.probe_spacing = 1.5
	settings.media = MEDIA
	if !testing.expect(t, gpu.renderer_init(&f.renderer, {device = device, width = WIDTH, height = HEIGHT, settings = settings, shaders = &loaded}), f.renderer.error) {return false}
	folder := base.test_folder(t, "fog-gpu")
	if folder == "" || !testing.expect(t, host.assets_init(&f.assets, {root = folder, renderer = &f.renderer})) {return false}
	f.app = host.App{allocator = context.allocator, renderer = &f.renderer, assets = &f.assets, device = device}
	cube := host.assets_shape(&f.assets, .Cube)
	if !testing.expect(t, cube != nil) {return false}
	f.cube = cube.handle
	gpu.scene_world(&f.renderer, 1)
	return true
}

@(private = "file")
gpu_fixture_destroy :: proc(f: ^Gpu_Fixture) {
	if f.device == nil {return}
	host.assets_destroy(&f.assets)
	gpu.renderer_destroy(&f.renderer)
	fog_gpu_free(&f.state)
}

@(private = "file")
trs :: proc(position, scale: [3]f32) -> matrix[4, 4]f32 {
	m: matrix[4, 4]f32 = 1
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

// One frame of the fog volumes at a time of the world.
@(private = "file")
fog_frame :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, seconds: f32, fogs: []Fog_Volume, places: []volume.Volume, poses: []mm.Transform, cut := false, outlines: [][]mm.Path_Point = nil) {
	fog_clear(&f.state)
	for fog, i in fogs {volume_gpu(&f.state, fog, places[i], poses[i], outlines != nil ? outlines[i] : nil)}
	f.app.time = seconds
	fog_submit(&f.state, &f.app)
	testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = seconds, camera_cut = cut}), f.renderer.error)
}

@(private = "file")
Image :: struct {
	pixels: []u8,
	width:  int,
}

@(private = "file")
capture :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> (image: Image, ok: bool) {
	rhi.device_wait_idle(f.device)
	pixels, w, _, captured := gpu.renderer_capture(&f.renderer)
	testing.expect(t, captured, f.renderer.error)
	return {pixels, w}, captured
}

@(private = "file")
luma :: proc(image: Image, x, y: int) -> f32 {
	i := (y * image.width + x) * 4
	return 0.2126 * f32(image.pixels[i]) + 0.7152 * f32(image.pixels[i + 1]) + 0.0722 * f32(image.pixels[i + 2])
}

@(private = "file")
expect_clean :: proc(t: ^testing.T, d: ^rhi.Device) {
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(d), rhi.device_validation_message(d))
}

// Looking down at a dark ground under a fog of the whole world, or of
// everything under a plane high over it, the fog of the ground thickens with
// the distance past the 128 m of the grid, without a step where the grid
// ends: the medium past it goes on in closed form.
@(test)
fog_goes_on_past_the_grid_without_a_seam :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	for place in ([2]volume.Volume{{shape = .Unbounded}, volume.plane()}) {fog_past_the_grid(t, f, place)}
}

@(private = "file")
fog_past_the_grid :: proc(t: ^testing.T, f: ^Gpu_Fixture, place: volume.Volume) {
	r := &f.renderer
	gpu.scene_set_environment(r,{direction = linalg.normalize([3]f32{0.4, 0.5, 0.6}), color = {1, 1, 1}, illuminance = 2 * math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.3, 0.4, 0.6}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, -2000}, {8000, 0.2, 8000}), tint = {0.02, 0.02, 0.02}}},true)
	HIGH :: f32(40)
	forward := linalg.normalize([3]f32{0, -0.3, -1})
	camera := gpu.Camera{position = {0, HIGH, 0}, forward = forward, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.004, color = {1, 1, 1}, anisotropy = 0.3}
	fogs := []Fog_Volume{haze}
	places := []volume.Volume{place}
	poses := []mm.Transform{{position = {0, 1000, 0}, rotation = 1, scale = 1}}
	for i in 0 ..< 40 {fog_frame(t, f, camera, f32(i) / 60, fogs, places, poses, cut = i == 0)}
	image, ok := capture(t, f)
	if !ok {return}
	defer delete(image.pixels)
	// The view depth of the ground under each row of the middle column.
	right := linalg.normalize(linalg.cross(forward, [3]f32{0, 1, 0}))
	up := linalg.cross(right, forward)
	focal := 1 / math.tan(math.to_radians(f32(30)))
	depths: [HEIGHT]f32
	lumas: [HEIGHT]f32
	for y in 0 ..< HEIGHT {
		ndc_y := 1 - 2 * (f32(y) + 0.5) / HEIGHT
		ray := forward + up * (ndc_y / focal)
		depths[y] = ray.y < -1e-3 ? HIGH / -ray.y : max(f32)
		lumas[y] = 0
		for x in WIDTH / 2 - 2 ..< WIDTH / 2 + 2 {lumas[y] += luma(image, x, y) / 4}
	}
	// Rows from near to far go up the image; the step where the grid ends is no bigger than those around it.
	boundary := -1
	for y in 1 ..< HEIGHT {
		if depths[y] <= render.MEDIA_DISTANCE && depths[y - 1] > render.MEDIA_DISTANCE {boundary = y; break}
	}
	if !testing.expectf(t, boundary > 2 && boundary < HEIGHT - 2, "the ground crosses the end of the grid in the view: %d", boundary) {return}
	step := abs(lumas[boundary - 1] - lumas[boundary])
	around := max(abs(lumas[boundary - 2] - lumas[boundary - 1]), abs(lumas[boundary] - lumas[boundary + 1]))
	testing.expectf(t, step <= around * 1.5 + 2, "the step where the grid ends %.2f must be like those around it %.2f (rows %v)", step, around, lumas[boundary - 3:boundary + 3])
	// Far past the grid the ground is fogged more than where the grid ends.
	far := -1
	for y in 0 ..< HEIGHT {
		if depths[y] < 600 && depths[y] > 400 {far = y; break}
	}
	if testing.expect(t, far >= 0) {
		testing.expectf(t, lumas[far] > lumas[boundary] + 8, "%v: the ground %.0f m away (%.1f) must be foggier than at the end of the grid (%.1f)", place.shape, depths[far], lumas[far], lumas[boundary])
	}
	// Each row further is foggier.
	for y in far + 1 ..< boundary {
		testing.expectf(t, lumas[y] <= lumas[y - 1] + 1, "row %d (%.0f m) %.1f, row %d %.1f", y, depths[y], lumas[y], y - 1, lumas[y - 1])
	}
	expect_clean(t, f.device)
}

// With no light at all, a fog that absorbs everything it stops shows its
// glow where it is thick, in the grid and past it, with the hue of its glow;
// without a glow it is black.
@(test)
a_fog_shows_its_glow_without_any_light :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -400}, {800, 800, 1}), tint = {0, 0, 0}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	places := []volume.Volume{volume.box({300, 300, 250})}
	poses := []mm.Transform{{position = {0, 0, -150}, rotation = 1, scale = 1}}
	centre :: proc(image: Image, x, y: int) -> [3]f32 {
		i := (y * image.width + x) * 4
		return {f32(image.pixels[i]), f32(image.pixels[i + 1]), f32(image.pixels[i + 2])}
	}
	shown: [2][3]f32
	for glow, k in ([2][3]f32{{0.2, 0, 1}, {}}) {
		fogs := []Fog_Volume{{sun_scale = 1, ambient_scale = 1, density = 0.02, glow = glow}}
		for i in 0 ..< 30 {fog_frame(t, f, camera, f32(i) / 60, fogs, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		defer delete(image.pixels)
		shown[k] = centre(image, WIDTH / 2, HEIGHT / 2)
	}
	lit := shown[0]
	testing.expectf(t, lit.b > 60 && lit.b > lit.r + 20 && lit.r > lit.g + 10, "the glow shows with its hue, blue over red over green: %v", lit)
	testing.expectf(t, max(shown[1].r, shown[1].g, shown[1].b) < 3, "without a glow the fog shows nothing: %v", shown[1])
	expect_clean(t, f.device)
}

@(test)
variable_fog_reduces_raster_detail_without_removing_instances :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	// Every patch faces the eye beyond the opaque limit of a uniform fog of
	// the same density. The wisps can still open a gap.
	sheet: geom.Mesh_Buffer
	geom.mesh_buffer_init(&sheet, context.allocator)
	defer geom.mesh_buffer_destroy(&sheet)
	if !testing.expect(t, geom.plane_build(&sheet, {32, 32}, 24, 24)) {return}
	for &p in sheet.positions {p.y = 0.5 * math.sin(p.x) * math.cos(p.z)}
	made: host.Mesh_Render_Geometry
	host.assets_render_geometry_init(&made)
	defer host.assets_render_geometry_destroy(&made)
	if !testing.expect(t, host.assets_render_geometry_make(
		geom.mesh_buffer_view(&sheet), nil, 0, &made, {}, levels = true,
	)) {return}
	mesh, added := gpu.mesh_add_geometry(r, made.geometry, nil)
	if !testing.expect(t, added, r.error) {return}
	instance := gpu.Instance_Desc{object_id = 1, mesh = mesh, transform = gpu.Mat4(1), tint = 1}
	if !testing.expect(t, gpu.scene_update(r, 0, {instance}, true), r.error) {return}
	camera := gpu.Camera{
		position = {0, 64, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
		fov_y = 90, near = 0.05, far = 150, exposure = gpu.UNIT_EXPOSURE,
	}
	// Put the coarsest cut between the clear and the doubled pixel footprints.
	peak: f32
	for c in made.geometry.clusters {
		error := gpu.lod_pixels(c.lod.xyz, c.lod.w, c.error, camera.position, camera.near, {0, 2.0 / HEIGHT})
		peak = max(peak, error)
	}
	if !testing.expect(t, peak > 0) {return}
	settings := r.settings
	settings.lod_error_pixels = 0.75 * peak
	if !testing.expect(t, gpu.renderer_apply_settings(r, settings), r.error) {return}
	fogs := []Fog_Volume{{sun_scale = 1, ambient_scale = 1, density = 1, variable = true, wisp_size = 8}}
	places := []volume.Volume{volume.box({100, 100, 100})}
	poses := []mm.Transform{{position = camera.position, rotation = 1, scale = 1}}
	drawn: [3]u32
	for count, run in ([3]int{0, 1, 0}) {
		for i in 0 ..< 6 {
			fog_frame(t, f, camera, f32(6 * run + i) / 60, fogs[:count], places[:count], poses[:count], cut = i == 0)
		}
		stats := gpu.renderer_stats(r)
		testing.expect_value(t, stats.visible_instances, u32(1))
		testing.expect_value(t, stats.tlas_instances, u32(1))
		drawn[run] = stats.raster_triangles
	}
	testing.expectf(t, drawn[1] > 0 && drawn[1] < drawn[0] && drawn[0] == drawn[2],
	                "triangles in clear air, wisps and clear air again: %v", drawn)
	expect_clean(t, f.device)
}

@(test)
opaque_fog_culls_only_the_camera_and_keeps_a_distant_light_in_clear_air :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({-3, 0, -8}, {1, 1, 1}), tint = {1, 1, 1}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, -60}, {12, 12, 1}), tint = {1, 1, 1}, emission = {8000, 8000, 8000}},
	}, true)
	camera := gpu.Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 150, exposure = gpu.UNIT_EXPOSURE}
	places := []volume.Volume{volume.box({100, 100, 100}), volume.box({1, 1, 1})}
	// A clearing off camera invalidates the sphere but leaves the centre ray unchanged.
	poses := []mm.Transform{{rotation = 1, scale = 1}, {position = {8, 0, 2}, rotation = 1, scale = 1}}
	fogs := []Fog_Volume{{sun_scale = 1, ambient_scale = 1, density = 1, glow = {0.08, 0.12, 0.2}}, {sun_scale = 1, ambient_scale = 1}}
	center: [4]f32
	traced: u32
	for count, run in ([4]int{0, 1, 2, 0}) {
		for i in 0 ..< 8 {
			fog_frame(t, f, camera, f32(8 * run + i) / 60, fogs[:count], places[:count], poses[:count], cut = i == 0)
		}
		image, ok := capture(t, f)
		if !ok {return}
		center[run] = luma(image, WIDTH / 2, HEIGHT / 2)
		delete(image.pixels)
		stats := gpu.renderer_stats(r)
		if run == 0 {traced = stats.tlas_instances}
		testing.expect_value(t, stats.tlas_instances, traced)
		testing.expect_value(t, stats.visible_instances, u32(1 if count == 1 else 2))
	}
	testing.expectf(t, center[0] > center[1] + 40 && abs(center[1] - center[2]) < 3 && abs(center[0] - center[3]) < 3,
	                "clear, culled, drawn through identical fog and clear again: %v", center)

	// Even a dense fog starting at 140 m leaves some of the face at 128 m
	// visible until 185 m. Test the actual filtered image across that slice.
	settings := r.settings
	settings.media.far_slices = 16
	testing.expect(t, gpu.renderer_apply_settings(r, settings), r.error)
	camera.far = 500
	places[0] = volume.box({300, 300, 300})
	fogs[0] = {density = 2, start_distance = 140}
	gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, -160}, {15, 15, 1}), tint = {1, 1, 1}, emission = {8000, 8000, 8000}},
	}, true)
	for count, run in ([2]int{1, 2}) {
		for i in 0 ..< 8 {
			fog_frame(t, f, camera, f32(32 + 8 * run + i) / 60, fogs[:count], places[:count], poses[:count], cut = i == 0)
		}
		image, ok := capture(t, f)
		if !ok {return}
		center[run] = luma(image, WIDTH / 2, HEIGHT / 2)
		delete(image.pixels)
		testing.expect_value(t, gpu.renderer_stats(r).visible_instances, u32(1))
	}
	testing.expectf(t, center[0] > 40 && abs(center[0] - center[1]) < 3, "interpolated light: %v", center[:2])

	// The lamp lies beyond the fog plane, but its range reaches the near side
	// wall. The clearing restores the far cube without changing that lighting.
	fogs[0] = {density = 1}
	if !testing.expect(t, gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({-0.5, 0, -1.4}, {0.1, 4, 2}), tint = 1},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, -60}, {12, 12, 1}), tint = 1},
	}, true), r.error) {return}
	lamp := gpu.Light_Desc{position = {16, 0, -48}, color = 1, intensity = 24000, range = 84, radius = 0.1}
	wall: [3]f32
	for count, run in ([3]int{1, 1, 2}) {
		if run == 1 && !testing.expect(t, gpu.scene_light_update(r, 0, lamp), r.error) {return}
		for i in 0 ..< 8 {
			fog_frame(t, f, camera, f32(48 + 8 * run + i) / 60, fogs[:count], places[:count], poses[:count], cut = i == 0)
		}
		image, ok := capture(t, f)
		if !ok {return}
		wall[run] = block(image, {WIDTH / 4 - 4, HEIGHT / 2 - 4}, {WIDTH / 4 + 4, HEIGHT / 2 + 4})
		delete(image.pixels)
		stats := gpu.renderer_stats(r)
		testing.expect_value(t, stats.tlas_instances, traced)
		testing.expect_value(t, stats.visible_instances, u32(count))
	}
	testing.expectf(t, wall[1] > wall[0] + 20 && abs(wall[1] - wall[2]) < 3,
	                "near wall with lamp off, on and on with a clearing: %v", wall)
	expect_clean(t, f.device)
}

// Looking at a black wall 400 m away through a fog that glows with no light:
// nearer the eye than its start distance it holds no medium, so the farther
// it begins, the less of it shows, in the grid and past it, and one that
// begins past the wall shows nothing.
@(test)
a_fog_begins_at_its_start_distance :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -400}, {800, 800, 1}), tint = {0, 0, 0}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	places := []volume.Volume{volume.box({300, 300, 250})}
	poses := []mm.Transform{{position = {0, 0, -150}, rotation = 1, scale = 1}}
	// Within the grid, past it, and past the wall.
	starts := [4]f32{0, 60, render.MEDIA_DISTANCE + 170, 1000}
	shown: [len(starts)]f32
	for start, k in starts {
		fogs := []Fog_Volume{{sun_scale = 1, ambient_scale = 1, density = 0.004, glow = {1, 1, 1}, start_distance = start}}
		for i in 0 ..< 30 {fog_frame(t, f, camera, f32(i) / 60, fogs, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		defer delete(image.pixels)
		shown[k] = luma(image, WIDTH / 2, HEIGHT / 2)
	}
	testing.expectf(t, shown[0] > 40, "a fog from the eye shows its glow: %v", shown)
	for k in 1 ..< len(starts) {
		testing.expectf(t, shown[k] < shown[k - 1] - 2, "a fog that begins at %v m shows less than one at %v m: %v", starts[k], starts[k - 1], shown)
	}
	testing.expectf(t, shown[len(starts) - 1] < 3, "a fog that begins past the wall shows nothing: %v", shown)
	expect_clean(t, f.device)
}

// A frame whose volumes stop no light, dry boxes and media without density,
// draws no fog; one with a medium or a fog of the world that stops some does.
@(test)
fog_draws_nothing_for_volumes_that_stop_no_light :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0.2, 0.2, 0.2}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	box := mm.Transform{position = {0, 0, -6}, rotation = 1, scale = {4, 3, 5}}
	water := Medium{box = box, density = 0.3, color = {0.1, 0.6, 0.7}, anisotropy = 0.6, carved = true, sun_only = true, shade = {0.3, 0.3, 0.3}, glass = true}
	Case :: struct {
		name:  string,
		media: []Medium,
		fogs:  []Fog_Volume,
		drawn: bool,
	}
	cases := []Case{
		{"nothing", nil, nil, false},
		{"a dry box", {{box = box, priority = 1, dry = true}}, nil, false},
		{"a medium without density", {{box = box, density = 0, color = {1, 1, 1}, sun_only = true, shade = 0.2}}, nil, false},
		{"a dry box over a medium without density", {{box = box, color = {1, 1, 1}, carved = true}, {box = box, priority = 1, dry = true}}, nil, false},
		{"a dry box and water", {water, {box = box, priority = 1, dry = true}}, nil, true},
		{"a fog of the world by a dry box", {{box = box, priority = 1, dry = true}}, {{density = 0.05, color = {1, 1, 1}}}, true},
	}
	for c in cases {
		fog_clear(&f.state)
		for fog in c.fogs {volume_gpu(&f.state, fog, volume.box({0.5, 0.5, 0.5}), box, nil)}
		for medium in c.media {testing.expectf(t, medium_gpu(&f.state, medium), "%s: the medium goes into the frame", c.name)}
		before := r.node_count
		fog_submit(&f.state, &f.app)
		testing.expectf(t, (r.node_count > before) == c.drawn, "%s: the fog drawn is %v, not %v", c.name, r.node_count > before, c.drawn)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	expect_clean(t, f.device)
}

// Looking down at a dark ground through a fog in an L outline: the L is fogged, its notch, inside the
// box of the outline, is as clear as the ground without the fog.
@(test)
fog_in_an_outline_fills_its_loop_and_not_its_box :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r,{direction = linalg.normalize([3]f32{0.4, 0.5, 0.6}), color = {1, 1, 1}, illuminance = 2 * math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.3, 0.4, 0.6}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {200, 0.2, 200}), tint = {0.02, 0.02, 0.02}}},true)
	HIGH :: f32(30)
	camera := gpu.Camera{position = {0, HIGH, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	l := []mm.Path_Point{{position = {-8, 0, -8}}, {position = {8, 0, -8}}, {position = {8, 0, 0}}, {position = {0, 0, 0}}, {position = {0, 0, 8}}, {position = {-8, 0, 8}}}
	dense := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.3, color = {1, 1, 1}}
	frames :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, fogs: []Fog_Volume, l: []mm.Path_Point) -> (image: Image, ok: bool) {
		for i in 0 ..< 20 {fog_frame(t, f, camera, f32(i) / 60, fogs, {volume.outline(10)}, {{position = {0, 2, 0}, rotation = 1, scale = 1}}, outlines = {l})}
		return capture(t, f)
	}
	clear, clear_ok := frames(t, f, camera, {}, l)
	if !clear_ok {return}
	defer delete(clear.pixels)
	fogged, fogged_ok := frames(t, f, camera, {dense}, l)
	if !fogged_ok {return}
	defer delete(fogged.pixels)
	// A place of the ground in the image: +X to the right, +Z down.
	at :: proc(x, z: f32) -> (low, high: [2]int) {
		scale := f32(HEIGHT / 2) / (HIGH * math.tan(math.to_radians(f32(30))))
		p := [2]int{WIDTH / 2 + int(x * scale), HEIGHT / 2 + int(z * scale)}
		return p - 2, p + 2
	}
	in_l, in_l_high := at(-4, -4)
	notch, notch_high := at(4, 4)
	testing.expectf(t, block(fogged, in_l, in_l_high) > block(clear, in_l, in_l_high) + 8, "the L is fogged: %.1f, clear %.1f", block(fogged, in_l, in_l_high), block(clear, in_l, in_l_high))
	testing.expectf(t, difference(fogged, clear, notch, notch_high) < 1, "the notch is clear: %.1f apart", difference(fogged, clear, notch, notch_high))
	expect_clean(t, f.device)
}

// The mean of a block of rows and columns of the image.
@(private = "file")
block :: proc(image: Image, low, high: [2]int) -> f32 {
	sum, n: f32
	for y in low.y ..< high.y {
		for x in low.x ..< high.x {
			sum += luma(image, x, y)
			n += 1
		}
	}
	return sum / n
}

@(private = "file")
difference :: proc(a, b: Image, low, high: [2]int) -> f32 {
	sum, n: f32
	for y in low.y ..< high.y {
		for x in low.x ..< high.x {
			sum += abs(luma(a, x, y) - luma(b, x, y))
			n += 1
		}
	}
	return sum / n
}

// A variable volume lit by the sun: its wisps vary where a homogeneous one
// of the same density is even, about as much fog on the whole, and they
// drift. What the history keeps is the light alone: after a second of
// drifting the image is the one a view without history draws at that time.
@(test)
fog_wisps_vary_drift_and_leave_no_trail :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r,{direction = linalg.normalize([3]f32{0.5, 0.6, 0.4}), color = {1, 1, 1}, illuminance = 3 * math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.05, 0.06, 0.08}})
	gpu.scene_update(r,0,{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {80, 0.2, 80}), tint = {0.05, 0.05, 0.05}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 6, -14}, {40, 12, 0.5}), tint = {0.02, 0.02, 0.02}},
	},true)
	camera := gpu.Camera{position = {0, 2, 10}, forward = {0, -0.05, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	// A slab across the view: what the eye sees of it crosses a wisp or two.
	even := FOG_VOLUME_DEFAULT
	even.density, even.anisotropy = 0.3, 0.3
	varied := even
	varied.variable = true
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	poses := []mm.Transform{{position = {0, 3, -2}, rotation = 1, scale = {24, 6, 2}}}
	DT :: f32(1.0 / 60)
	low, high := [2]int{WIDTH / 8, HEIGHT / 3}, [2]int{WIDTH * 7 / 8, HEIGHT * 2 / 3}
	for i in 0 ..< 30 {fog_frame(t, f, camera, f32(i) * DT, {even}, places, poses)}
	plain, plain_ok := capture(t, f)
	if !plain_ok {return}
	defer delete(plain.pixels)
	seconds := f32(100)
	for i in 0 ..< 30 {fog_frame(t, f, camera, seconds + f32(i) * DT, {varied}, places, poses, cut = i == 0)}
	seconds += 29 * DT
	first, first_ok := capture(t, f)
	if !first_ok {return}
	defer delete(first.pixels)
	plain_mean := block(plain, low, high)
	mean := block(first, low, high)
	varies := difference(plain, first, low, high)
	testing.expectf(t, varies > 2, "the wisps are thicker and thinner than an even fog here and there: %.2f", varies)
	testing.expectf(t, abs(mean - plain_mean) < 0.15 * plain_mean, "about as much fog on the whole: %.1f against %.1f", mean, plain_mean)
	for i in 1 ..= 60 {fog_frame(t, f, camera, seconds + f32(i) * DT, {varied}, places, poses)}
	seconds += 60 * DT
	later, later_ok := capture(t, f)
	if !later_ok {return}
	defer delete(later.pixels)
	moved := difference(first, later, low, high)
	testing.expectf(t, moved > 1, "a second later the wisps moved: %.2f", moved)
	// The same time again with no history.
	fog_frame(t, f, camera, seconds, {varied}, places, poses, cut = true)
	fresh, fresh_ok := capture(t, f)
	if !fresh_ok {return}
	defer delete(fresh.pixels)
	trail := difference(later, fresh, low, high)
	testing.expectf(t, trail < 0.25 * moved, "what the history kept leaves no trail: %.2f against the %.2f the wisps moved", trail, moved)
	expect_clean(t, f.device)
}

// The mean of each channel over a block of the image.
@(private = "file")
channels :: proc(image: Image, low, high: [2]int) -> (mean: [3]f32) {
	n: f32
	for y in low.y ..< high.y {
		for x in low.x ..< high.x {
			i := (y * image.width + x) * 4
			mean += {f32(image.pixels[i]), f32(image.pixels[i + 1]), f32(image.pixels[i + 2])}
			n += 1
		}
	}
	return mean / n
}

// A pane of blue glass before a black wall: the fog between the eye and the
// pane goes over the glass, as white as beside it, and the fog between the
// pane and the wall comes through the glass, blue.
@(test)
fog_in_front_of_glass_goes_over_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	blue := gpu.DEFAULT_MATERIAL
	blue.base_color, blue.alpha_mode, blue.roughness, blue.transmission = {0.02, 0.02, 1}, .Blend, 0.05, 1
	gpu.materials_set(r, {blue})
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	pane := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 0, -6}, {4, 4, 0.05}), material = 1, tint = {1, 1, 1}}
	gpu.scene_set_environment(r,{direction = linalg.normalize([3]f32{0.6, 0.5, 0.3}), color = {1, 1, 1}, illuminance = 3 * math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{wall, pane},true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.25, color = {1, 1, 1}}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	through_low, through_high := [2]int{WIDTH / 2 - 6, HEIGHT / 2 - 6}, [2]int{WIDTH / 2 + 6, HEIGHT / 2 + 6}
	beside_low, beside_high := [2]int{WIDTH * 7 / 8, HEIGHT / 2 - 6}, [2]int{WIDTH - 4, HEIGHT / 2 + 6}
	// From the eye to just in front of the pane, and from just behind it to the wall.
	in_front := []mm.Transform{{position = {0, 0, -2.4}, rotation = 1, scale = {60, 60, 6.8}}}
	behind := []mm.Transform{{position = {0, 0, -18}, rotation = 1, scale = {60, 60, 23.6}}}
	for poses, side in ([2][]mm.Transform{in_front, behind}) {
		for i in 0 ..< 20 {fog_frame(t, f, camera, f32(i) / 60, {haze}, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		defer delete(image.pixels)
		beside, through := channels(image, beside_low, beside_high), channels(image, through_low, through_high)
		if !testing.expectf(t, beside.r > 40, "the fog beside the pane shows: %v", beside) {continue}
		if side == 0 {
			testing.expectf(t, through.r > 0.8 * beside.r && through.g > 0.8 * beside.g, "the fog in front of the glass is not filtered by it: %v through, %v beside", through, beside)
		} else {
			testing.expectf(t, through.r < 0.25 * beside.r && through.b > 2 * through.r, "the fog behind the glass comes through its filter: %v through, %v beside", through, beside)
		}
	}
	expect_clean(t, f.device)
}

// A red forward blend that covers all behind it, before a black wall: a thick
// fog hides it as it hides the wall beside it; a thinner fog in front of a
// clear pane before it dims it once, as much as without the pane, not once
// more behind the glass.
@(test)
forward_blends_go_behind_the_fog :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	red := gpu.DEFAULT_MATERIAL
	red.alpha_mode, red.opacity, red.unlit = .Blend, 1, true
	red.base_color, red.emission, red.emission_mode = {}, {1, 0, 0}, .Relative
	clear := gpu.DEFAULT_MATERIAL
	clear.base_color, clear.alpha_mode, clear.roughness, clear.transmission = {1, 1, 1}, .Blend, 0.05, 1
	gpu.materials_set(r, {red, clear})
	gpu.scene_set_environment(r, {}, {})
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	sheet := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 0, -12}, {6, 6, 0.05}), material = 1, tint = {1, 1, 1}}
	pane := gpu.Instance_Desc{object_id = 3, mesh = f.cube, transform = trs({0, 0, -6}, {4, 4, 0.05}), material = 2, tint = {1, 1, 1}}
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	through_low, through_high := [2]int{WIDTH / 2 - 6, HEIGHT / 2 - 6}, [2]int{WIDTH / 2 + 6, HEIGHT / 2 + 6}
	beside_low, beside_high := [2]int{WIDTH * 7 / 8, HEIGHT / 2 - 6}, [2]int{WIDTH - 4, HEIGHT / 2 + 6}
	Case :: struct {density: f32, depth: f32, pane: bool}
	cases := [3]Case{
		{density = 0.4, depth = 16},  // thick, from the eye past the sheet
		{density = 0.12, depth = 5},  // thin, from the eye to before where the pane is
		{density = 0.12, depth = 5, pane = true},
	}
	shown: [3][2][3]f32
	for c, k in cases {
		gpu.scene_update(r, 0, c.pane ? {wall, sheet, pane} : {wall, sheet}, true)
		haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = c.density, glow = {0.6, 0.6, 0.6}}
		poses := []mm.Transform{{position = {0, 0, -c.depth / 2}, rotation = 1, scale = {60, 60, c.depth}}}
		for i in 0 ..< 20 {fog_frame(t, f, camera, f32(i) / 60, {haze}, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		defer delete(image.pixels)
		shown[k] = {channels(image, through_low, through_high), channels(image, beside_low, beside_high)}
	}
	thick, thin, glazed := shown[0], shown[1], shown[2]
	testing.expectf(t, thick[1].g > 40 && thick[0].g > 0.7 * thick[1].g && thick[0].r < thick[1].r + 40, "the thick fog hides the sheet as it hides the wall: %v through, %v beside", thick[0], thick[1])
	testing.expectf(t, thin[0].r > thin[0].g + 30 && thin[0].g > 10, "the thin fog dims the sheet and shows over it: %v", thin[0])
	testing.expectf(t, abs(glazed[0].r - thin[0].r) < 0.08 * thin[0].r && abs(glazed[0].g - thin[0].g) < 0.1 * thin[0].g + 3, "behind the pane the fog in front dims the sheet once: %v with the pane, %v without", glazed[0], thin[0])
	expect_clean(t, f.device)
}

// A fog in front of a black wall shows what of the light of the sun and of a
// lamp it scatters by the share of each that media scatter: none of a light
// whose share is 0, more of one whose share is 2 than of one whose share is 1.
@(test)
fog_scatters_the_share_of_each_light :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	gpu.scene_update(r, 0, {wall}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.25, color = {1, 1, 1}}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	poses := []mm.Transform{{position = {0, 0, -6}, rotation = 1, scale = {60, 60, 8}}}
	low, high := [2]int{WIDTH / 2 - 12, HEIGHT / 2 - 12}, [2]int{WIDTH / 2 + 12, HEIGHT / 2 + 12}
	for lamp in ([]bool{false, true}) {
		seen: [3]f32
		for share, i in ([3]f32{0, 1, 2}) {
			sun := gpu.Sun_Desc{direction = linalg.normalize([3]f32{0.6, 0.5, 0.3}), color = {1, 1, 1}, illuminance = 2 * math.PI, enabled = !lamp, indirect = 1, scattering = share}
			gpu.scene_set_environment(r, sun, {sky = {0.002, 0.002, 0.002}})
			if lamp {
				gpu.scene_light_update(r, 0, {position = {0, 0, -6}, color = {1, 1, 1}, intensity = 6 * math.PI, range = 20, radius = 0.05, indirect = 1, scattering = share})
			} else if len(r.scene.lights) > 0 {
				gpu.scene_light_remove(r, 0)
			}
			for frame in 0 ..< 20 {fog_frame(t, f, camera, f32(frame) / 60, {haze}, places, poses, cut = frame == 0)}
			image, ok := capture(t, f)
			if !ok {return}
			c := channels(image, low, high)
			delete(image.pixels)
			seen[i] = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
		}
		what := "the lamp" if lamp else "the sun"
		testing.expectf(t, seen[1] > 30 && seen[0] < 0.2 * seen[1], "%s lights the fog by its share: %.1f with none, %.1f with all", what, seen[0], seen[1])
		testing.expectf(t, seen[2] > seen[1] + 5, "%s lights the fog more with twice its share: %.1f, not above %.1f", what, seen[2], seen[1])
	}
	expect_clean(t, f.device)
}

// A beam crosses the view at seven metres. Dry rooms in front of it shorten
// the wet path without moving either the light or the scattering region.
@(test)
water_lights_follow_shadows_and_the_wet_path_to_the_eye :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -20}, {100, 100, 1}), tint = 0}
	block := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({1.5, 0, -7}, {0.3, 6, 6}), tint = 0}
	camera := gpu.Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100, exposure = gpu.UNIT_EXPOSURE}
	sea := Medium{box = {rotation = 1, scale = {60, 60, 60}}, density = 0.14, color = 1, carved = true, shade = {0.42, 0.13, 0.025}, glass = true}
	room := Medium{box = {rotation = 1, scale = {10, 10, 10}}, priority = 2, dry = true}
	short := Medium{box = {rotation = 1, scale = {8, 8, 4}}, priority = 1, dry = true}
	beam := gpu.Light_Desc{position = {3, 0, -7}, color = 1, intensity = 40, range = 10, radius = 0.05, direction = {-1, 0, 0}, cone = 0.4, inner = 0.8}
	// An index-matched interface at the end of the dry segment only absorbs
	// the wall. The beam has already travelled from its own depth to the eye.
	plane := host.assets_shape(&f.assets, .Plane)
	if !testing.expect(t, plane != nil) {return}
	water := gpu.DEFAULT_MATERIAL
	water.alpha_mode, water.transmission, water.thickness, water.roughness, water.ior = .Blend, 1, 1, 0.02, 1
	water.attenuation_distance = 1
	for loss, i in sea.shade {water.attenuation_color[i] = math.exp(-loss)}
	gpu.materials_set(r, {water})
	sheet := gpu.Instance_Desc{object_id = 3, mesh = plane.handle, material = 1, tint = 1, transform = trs({0,0,-5},{20,0,0})}
	sheet.transform[1,2], sheet.transform[2,1] = -20, 1
	Case :: struct {share: f32, dry, blocked, shadowless, sheet, outside: bool}
	cases := [?]Case{{}, {share=1}, {share=1,dry=true}, {share=1,dry=true,blocked=true},
	                 {share=1,dry=true,blocked=true,shadowless=true}, {share=1,dry=true,sheet=true},
	                 {share=1,outside=true}}
	seen: [len(cases)][3]f32
	for c, i in cases {
		instances := []gpu.Instance_Desc{wall, block}
		if c.sheet {instances[1] = sheet}
		testing.expect(t, gpu.scene_update(r, 0, instances[:2 if c.blocked || c.sheet else 1], true), r.error)
		beam.scattering, beam.shadowless = c.share, c.shadowless
		gpu.scene_light_update(r, 0, beam)
		for frame in 0 ..< 6 {
			fog_clear(&f.state)
			testing.expect(t, medium_gpu(&f.state, sea))
			if c.dry {
				testing.expect(t, medium_gpu(&f.state, room))
				testing.expect(t, medium_gpu(&f.state, short))
			} else if c.outside {
				beyond := room
				beyond.box.position.z, beyond.box.scale.z = -3, 5
				testing.expect(t, medium_gpu(&f.state, beyond))
			}
			fog_submit(&f.state, &f.app)
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, camera_cut = frame == 0}), r.error)
		}
		image, ok := capture(t, f)
		if !ok {return}
		seen[i] = channels(image, {WIDTH / 2 - 8, HEIGHT / 2 - 8}, {WIDTH / 2 + 8, HEIGHT / 2 + 8})
		delete(image.pixels)
	}
	off, wet, dry, dark, unshadowed := seen[0], seen[1], seen[2], seen[3], seen[4]
	testing.expectf(t, off.b < 3 && wet.b > 25 && wet.b > wet.r + 10, "only the beam lights the water in colour: %v", seen)
	testing.expectf(t, dry.r > wet.r + 10 && abs(dry.b - wet.b) < 0.2 * wet.b, "the five dry metres cost no red: %v", seen)
	testing.expectf(t, dark.b < 0.1 * dry.b && unshadowed.b > 0.9 * dry.b, "only a shadowed beam stops at the block: %v", seen)
	testing.expectf(t, linalg.length(seen[5] - dry) < 0.08 * linalg.length(dry), "the sheet must not absorb a beam twice: %v", seen)
	testing.expectf(t, abs(seen[6].r - dry.r) < 0.15 * dry.r, "the same dry distance beyond the eye: %v", seen)
	expect_clean(t, f.device)
}

// A closed hall far longer than the grid, with the sun outside and a fog
// inside: the fog past the grid scatters none of the sun the roof hides, as
// the fog in it, and looks as it does with a sun media do not scatter; with
// the roof off, the same fog past the grid shows the sun.
@(test)
fog_past_the_grid_scatters_no_sun_the_scene_hides :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	LONG :: f32(400)
	dark := [3]f32{0, 0, 0}
	walls := [6]gpu.Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.5, -LONG / 2}, {44, 1, LONG + 14}), tint = dark},
		{object_id = 2, mesh = f.cube, transform = trs({-20.5, 15, -LONG / 2}, {1, 32, LONG + 14}), tint = dark},
		{object_id = 3, mesh = f.cube, transform = trs({20.5, 15, -LONG / 2}, {1, 32, LONG + 14}), tint = dark},
		{object_id = 4, mesh = f.cube, transform = trs({0, 15, -LONG - 0.5}, {44, 32, 1}), tint = dark},
		{object_id = 5, mesh = f.cube, transform = trs({0, 15, 5.5}, {44, 32, 1}), tint = dark},
		{object_id = 6, mesh = f.cube, transform = trs({0, 30.5, -LONG / 2}, {44, 1, LONG + 14}), tint = dark},
	}
	camera := gpu.Camera{position = {0, 15, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 1000, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.004, color = {1, 1, 1}}
	places := []volume.Volume{volume.box({0.5, 0.5, 0.5})}
	poses := []mm.Transform{{position = {0, 15, -LONG / 2 + 2.5}, rotation = 1, scale = {39.8, 29.8, LONG + 4.8}}}
	low, high := [2]int{WIDTH / 2 - 6, HEIGHT / 2 - 6}, [2]int{WIDTH / 2 + 6, HEIGHT / 2 + 6}
	// Under the roof with the sun, under it with a sun media do not scatter, and open with the sun.
	cases := [3]struct {roofed: bool, share: f32}{{true, 1}, {true, 0}, {false, 1}}
	seen: [3]f32
	for c, k in cases {
		gpu.scene_set_environment(r,{direction = linalg.normalize([3]f32{0.3, 0.9, 0.2}), color = {1, 1, 1}, illuminance = 3 * math.PI, enabled = true, indirect = 1, scattering = c.share},{})
		gpu.scene_update(r, 0, walls[:c.roofed ? 6 : 5], true)
		for i in 0 ..< 30 {fog_frame(t, f, camera, f32(i) / 60, {haze}, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		seen[k] = block(image, low, high)
		delete(image.pixels)
	}
	shown := seen[2] - seen[1]
	testing.expectf(t, shown > 30, "with the roof off, the fog down the hall shows the sun: %.1f, %.1f without it", seen[2], seen[1])
	testing.expectf(t, abs(seen[0] - seen[1]) < 0.03 * shown, "under the roof, the fog down the hall past the grid scatters no sun: %.1f, %.1f without it, open %.1f", seen[0], seen[1], seen[2])
	expect_clean(t, f.device)
}

// A flat volume crossing a slice fills the same fraction along every ray in
// this view. Two overlapping rooms remove their union from that fraction.
@(test)
glass_shaft_density_covers_only_the_wet_part_of_a_slice :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	z := grid.cells.z / 2
	step := 1 + grid.distance / grid.scale
	near := grid.scale * (math.pow(step, f32(z) / f32(grid.cells.z)) - 1)
	far := grid.scale * (math.pow(step, f32(z + 1) / f32(grid.cells.z)) - 1)
	span := far - near
	camera := gpu.Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100}
	sea := Medium{density = 1, color = 1, carved = true, glass = true}
	room := Medium{priority = 1, dry = true}
	fractions := [?]f32{0.75, 0.5, 0.375}
	for expected, rooms in fractions {
		fog_clear(&f.state)
		// Leave the last slot for a thin wet volume or an overlapping room.
		// All preceding boxes miss this block, including at the screen edges.
		room.box = {{1000, 0, 0}, 1, {1, 1, 1}}
		for _ in 0 ..< CAPACITY - 1 - rooms {testing.expect(t, medium_gpu(&f.state, room))}
		sea.box = {{0, 0, -near - 0.5 * span}, 1, {100, 100, 0.75 * span}}
		testing.expect(t, medium_gpu(&f.state, sea))
		for i in 0 ..< rooms {
			center := 0.5 + f32(i) * 0.125
			room.box = {{0, 0, -near - center * span}, 1, {100, 100, 0.25 * span}}
			testing.expect(t, medium_gpu(&f.state, room))
		}
		fog_submit(&f.state, &f.app)
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, camera_cut = true}), f.renderer.error)
		medium := fog_grid_read(t, f, "fog medium")
		n := int(grid.cells.x * grid.cells.y)
		if !testing.expect(t, len(medium) == n * int(grid.cells.z)) {return}
		error: f32
		for cell in medium[int(z) * n:][:n] {error = max(error, abs(cell.r - expected), abs(cell.a))}
		testing.expectf(t, error < 0.002, "%d rooms: wet fraction %v, largest error %v", rooms, expected, error)
	}
	expect_clean(t, f.device)
}

// A two-metre stripe absorbs light in otherwise clear water. Moving the end of
// the ray past it must never lose that depth, even across non-scattering cells.
@(test)
fog_keeps_the_depth_of_a_water_stripe_before_a_glow :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	camera := gpu.Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 30, near = 0.1, far = 200}
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h := int(grid.cells.x), int(grid.cells.y)
	for loss, i in ([2][4]f16{{1, 0, 0, 1}, {10, 10, 10, 1}}) {
		texels: [16][4]f16
		texels[12], texels[13] = loss, loss
		texture, ok := gpu.texture_add_dynamic(r, 1, 16, .RGBA16F, false, "water stripe",
			mem.slice_data_cast([]u8, texels[:]))
		if !testing.expect(t, ok, r.error) {return}
		defer gpu.texture_remove(r, texture)
		render.frame_media(r, {{shape = .Plane, still = 50, ior = 1.33,
			optics = {loss = texture, low = {-8, -16}, size = {16, 16}}}})
		fog_clear(&f.state)
		testing.expect(t, medium_gpu(&f.state, {box = {{0, 0, -40}, 1, 100}, glass = true, shade = 0.01}))
		volume_gpu(&f.state, {density = 0.05, glow = 1}, volume.box({50, 50, 10}), {{0, 0, -40}, 1, 1}, nil)
		fog_submit(&f.state, &f.app)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, camera_cut = true}), r.error)
		if i == 0 {
			seen := fog_grid_read(t, f, of = .Media)
			if seen == nil {return}
			c := seen[((int(grid.cells.z) - 1) * h + h / 2) * w + w / 2]
			testing.expectf(t, c.g > 0 && abs(c.r / c.g - math.exp(f32(-2))) < 0.01,
				"red crosses two optical depths before the glow: %v", c)
		} else {
			light := fog_grid_read(t, f)
			if light == nil {return}
			for cell in light[:w * h * int(grid.cells.z)] {
				if !testing.expect(t, cell.a == 0, "the opaque stripe hides the glow") {break}
			}
		}
	}
	expect_clean(t, f.device)
}

// The cells of a grid as the last frame left them, as floats; nil without it.
@(private = "file")
fog_grid_read :: proc(t: ^testing.T, f: ^Gpu_Fixture, name := "fog light", of := render.Render_Resource.None) -> [][4]f32 {
	rhi.device_wait_idle(f.device)
	resource := of if of != .None else gpu.resource_declare(&f.renderer, name)
	for entry in f.renderer.main.extension_textures {
		if entry.resource != resource {continue}
		halves := make([][4]f16, int(entry.desc.width * entry.desc.height * max(entry.desc.depth, 1)), context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, entry.textures[entry.asked % 2 if entry.history else 0], mem.slice_to_bytes(halves)), rhi.device_error(f.device)) {return nil}
		light := make([][4]f32, len(halves), context.temp_allocator)
		for h, i in halves {light[i] = {f32(h.x), f32(h.y), f32(h.z), f32(h.w)}}
		return light
	}
	testing.expectf(t, false, "missing %s grid", name)
	return nil
}

// A horizontal cone seen from the side lights both halves of a uniform
// medium equally, including the thin penumbra near the lamp.
@(test)
a_beam_crossing_the_view_has_no_cell_noise :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	camera := gpu.Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100}
	beam := gpu.Light_Desc{position = {3, 0, -7}, direction = {-1, 0, 0},
		color = 1, intensity = 40, range = 12, radius = 0.05, cone = 0.4, inner = 0.65,
		scattering = 1, shadowless = true}
	gpu.scene_light_update(r, 0, beam)
	sea := Medium{box = {rotation = 1, scale = {60, 60, 60}}, density = 0.14,
		color = 1, carved = true, glass = true}
	testing.expect(t, medium_gpu(&f.state, sea))
	fog_submit(&f.state, &f.app)
	testing.expect(t, gpu.renderer_frame(r, {camera = camera, camera_cut = true}), r.error)
	cells := fog_grid_read(t, f)
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h := int(grid.cells.x), int(grid.cells.y)
	if !testing.expect(t, len(cells) >= w*h*int(grid.cells.z)) {return}
	total, difference: f32
	for z in 0 ..< int(grid.cells.z) {
		for y in 0 ..< h/2 {
			for x in 0 ..< w {
				top := cells[(z*h + y)*w + x].g
				bottom := cells[(z*h + h-1-y)*w + x].g
				total += top + bottom
				difference += abs(top - bottom)
			}
		}
	}
	testing.expectf(t, total > 0 && difference < 0.025*total,
		"matching sides of a smooth cone differ by %g of %g", difference, total)

	// A narrow horizontal beam straddles a slice boundary, missing both centres.
	z := 1
	for slice_depth(grid, f32(z)) < 7 {z += 1}
	depth := slice_depth(grid, f32(z))
	offset := depth * math.tan(f32(math.PI / 6)) / f32(h)
	beam.position = {offset + 2, -offset, -depth}
	beam.cone = 0.1 * min(depth - slice_depth(grid, f32(z - 1)),
		slice_depth(grid, f32(z + 1)) - depth)
	gpu.scene_light_update(r, 0, beam)
	fog_submit(&f.state, &f.app)
	if !testing.expect(t, gpu.renderer_frame(r, {camera = camera, camera_cut = true}), r.error) {return}
	crossing := fog_grid_read(t, f)
	if !testing.expect(t, len(crossing) == len(cells)) {return}
	for layer in z - 1 ..= z {
		testing.expectf(t, crossing[(layer*h + h/2)*w + w/2].g > 0,
			"beam missed in slice %d at depth %g", layer, depth)
	}
	expect_clean(t, f.device)
}

// A spotlight beam seen both from the side and from above has neither cell-noise
// asymmetry nor slice stair-stepping, and converges cleanly on frame 1 (camera cut)
// via 4x history-miss supersampling as well as over frames.
@(test)
a_spotlight_beam_is_smooth_from_above_and_side_and_converges_on_cut :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -40}, {200, 200, 1}), tint = 0}
	floor := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, -12, -10}, {200, 1, 200}), tint = 0}
	gpu.scene_update(r, 0, {wall, floor}, true)
	sea := Medium{box = {rotation = 1, scale = {80, 80, 80}}, density = 0.14, color = 1, anisotropy = 0.2, carved = true, glass = true}
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h, d := int(grid.cells.x), int(grid.cells.y), int(grid.cells.z)
	run_view :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, sea: Medium) -> (f1_grid, settled_grid: [][4]f32, f1_img, settled_img: Image, ok: bool) {
		for frame in 0 ..< 24 {
			fog_clear(&f.state)
			if !testing.expect(t, medium_gpu(&f.state, sea)) {return}
			fog_submit(&f.state, &f.app)
			if !testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, camera_cut = frame == 0}), f.renderer.error) {return}
			if frame == 0 {
				f1_grid = fog_grid_read(t, f)
				f1_img, ok = capture(t, f)
				if !ok || f1_grid == nil {return}
			}
		}
		settled_grid = fog_grid_read(t, f)
		settled_img, ok = capture(t, f)
		ok = ok && settled_grid != nil
		return
	}
	profile_roughness :: proc(values: []f32) -> (peak, rms_d2: f32) {
		for v in values {peak = max(peak, v)}
		if !(peak > 0) {return}
		sum_sq, count: f32
		for i in 1 ..< len(values) - 1 {
			if values[i] < 0.15 * peak {continue}
			d2 := values[i - 1] - 2 * values[i] + values[i + 1]
			sum_sq += d2 * d2
			count += 1
		}
		if count > 0 {rms_d2 = math.sqrt(sum_sq / count)}
		return
	}

	// (1) Side view: horizontal cone crossing the frustum, symmetric in Y.
	side_cam := gpu.Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100, exposure = gpu.UNIT_EXPOSURE}
	side_beam := gpu.Light_Desc{position = {3, 0, -7}, direction = {-1, 0, 0}, color = 1, intensity = 160, range = 12, radius = 0.05, cone = 0.4, inner = 0.65, scattering = 1, shadowless = true}
	gpu.scene_light_update(r, 0, side_beam)
	s1_grid, sN_grid, s1_img, sN_img, s_ok := run_view(t, f, side_cam, sea)
	if !s_ok {return}
	defer delete(s1_img.pixels)
	defer delete(sN_img.pixels)
	if !testing.expect(t, len(s1_grid) >= w*h*d && len(sN_grid) >= w*h*d) {return}
	for pass_idx in 0 ..< 2 {
		cells := s1_grid if pass_idx == 0 else sN_grid
		tot, diff: f32
		for z in 0 ..< d {
			for y in 0 ..< h / 2 {
				for x in 0 ..< w {
					top := cells[(z*h + y)*w + x].g
					bot := cells[(z*h + h - 1 - y)*w + x].g
					tot += top + bot
					diff += abs(top - bot)
				}
			}
		}
		limit := f32(0.035) if pass_idx == 0 else f32(0.02)
		testing.expectf(t, tot > 0 && diff < limit * tot, "side view pass %d Y asymmetry %g of %g", pass_idx, diff, tot)
	}
	// With a wall behind the cone, changes of slope must not concentrate
	// at column centres. Compare two pixels across each join to its interior.
	pitch := WIDTH / w
	testing.expect_value(t, pitch, 8)
	for image in ([2]Image{s1_img, sN_img}) {
		join, interior: f32
		for y in HEIGHT / 3 ..< 2 * HEIGHT / 3 {
			for x in WIDTH / 4 ..< 3 * WIDTH / 4 {
				bend := abs(luma(image, x-1, y) - 2*luma(image, x, y) + luma(image, x+1, y))
				if x % pitch == 3 || x % pitch == 4 {join += bend} else {interior += bend}
			}
		}
		testing.expectf(t, 3*join < 1.5*interior,
			"beam curvature at column joins %g vs interiors %g", 3*join, interior)
	}
	side_row1, side_rowN: [WIDTH]f32
	for x in 0 ..< WIDTH {
		side_row1[x] = 0.5 * (luma(s1_img, x, HEIGHT/2 - 1) + luma(s1_img, x, HEIGHT/2))
		side_rowN[x] = 0.5 * (luma(sN_img, x, HEIGHT/2 - 1) + luma(sN_img, x, HEIGHT/2))
	}
	s_peak1, s_d2_1 := profile_roughness(side_row1[:])
	s_peakN, s_d2_N := profile_roughness(side_rowN[:])
	testing.expectf(t, s_peakN > 15 && s_d2_N < 0.08 * s_peakN, "side settled beam roughness %.3f vs peak %.1f", s_d2_N, s_peakN)
	testing.expectf(t, s_peak1 > 15 && s_d2_1 < 0.12 * s_peak1, "side frame-1 beam roughness %.3f vs peak %.1f", s_d2_1, s_peak1)
	side_low, side_high := [2]int{WIDTH / 4, HEIGHT / 3}, [2]int{WIDTH * 3 / 4, HEIGHT * 2 / 3}
	side_mean := block(sN_img, side_low, side_high)
	side_cut_diff := difference(s1_img, sN_img, side_low, side_high)
	testing.expectf(t, side_mean > 8 && side_cut_diff < 0.12 * side_mean + 2, "side frame-1 supersampling vs settled: diff %.2f of mean %.1f", side_cut_diff, side_mean)

	// No camera cut. A changed share, a light moved out of view, and removal of
	// the last light must each clear the old cone in the frame they happen.
	for i in 0 ..< 3 {
		if i == 2 {
			gpu.scene_light_remove(r, 0)
		} else {
			edited := side_beam
			if i == 0 {edited.scattering = 0} else {edited.position.x += 100}
			testing.expect(t, gpu.scene_light_update(r, 0, edited))
		}
		for step in 0 ..< 2 {
			if step == 1 {testing.expect(t, gpu.scene_light_update(r, 0, side_beam))}
			fog_clear(&f.state)
			testing.expect(t, medium_gpu(&f.state, sea))
			fog_submit(&f.state, &f.app)
			testing.expect(t, gpu.renderer_frame(r, {camera = side_cam}), r.error)
			cells := fog_grid_read(t, f)
			if !testing.expect(t, len(cells) >= w*h*d) {return}
			peak: f32
			for cell in cells[:w*h*d] {peak = max(peak, cell.g)}
			testing.expectf(t, (peak > 0) == (step == 1), "beam edit %d step %d peak %g", i, step, peak)
		}
	}

	// (2) Top-down / oblique view: beam cutting across froxel Z slices, symmetric in X.
	top_cam := gpu.Camera{position = {0, 7, 1}, forward = linalg.normalize([3]f32{0, -7, -8}), up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100, exposure = gpu.UNIT_EXPOSURE}
	top_beam := gpu.Light_Desc{position = {0, 0, -2}, direction = {0, 0, -1}, color = 1, intensity = 320, range = 14, radius = 0.05, cone = 0.35, inner = 0.65, scattering = 1, shadowless = true}
	gpu.scene_light_update(r, 0, top_beam)
	t1_grid, tN_grid, t1_img, tN_img, t_ok := run_view(t, f, top_cam, sea)
	if !t_ok {return}
	defer delete(t1_img.pixels)
	defer delete(tN_img.pixels)
	if !testing.expect(t, len(t1_grid) >= w*h*d && len(tN_grid) >= w*h*d) {return}
	for pass_idx in 0 ..< 2 {
		cells := t1_grid if pass_idx == 0 else tN_grid
		tot, diff: f32
		for z in 0 ..< d {
			for y in 0 ..< h {
				for x in 0 ..< w / 2 {
					left := cells[(z*h + y)*w + x].g
					right := cells[(z*h + y)*w + w - 1 - x].g
					tot += left + right
					diff += abs(left - right)
				}
			}
		}
		limit := f32(0.06) if pass_idx == 0 else f32(0.04)
		testing.expectf(t, tot > 0 && diff < limit * tot, "top-down view pass %d X asymmetry %g of %g", pass_idx, diff, tot)
	}
	top_col1, top_colN: [HEIGHT]f32
	for y in 0 ..< HEIGHT {
		top_col1[y] = 0.5 * (luma(t1_img, WIDTH/2 - 1, y) + luma(t1_img, WIDTH/2, y))
		top_colN[y] = 0.5 * (luma(tN_img, WIDTH/2 - 1, y) + luma(tN_img, WIDTH/2, y))
	}
	t_peak1, t_d2_1 := profile_roughness(top_col1[:])
	t_peakN, t_d2_N := profile_roughness(top_colN[:])
	testing.expectf(t, t_peakN > 15 && t_d2_N < 0.08 * t_peakN, "top-down settled beam roughness %.3f vs peak %.1f", t_d2_N, t_peakN)
	testing.expectf(t, t_peak1 > 15 && t_d2_1 < 0.12 * t_peak1, "top-down frame-1 beam roughness %.3f vs peak %.1f", t_d2_1, t_peak1)
	top_low, top_high := [2]int{WIDTH / 3, HEIGHT / 4}, [2]int{WIDTH * 2 / 3, HEIGHT * 3 / 4}
	top_mean := block(tN_img, top_low, top_high)
	top_cut_diff := difference(t1_img, tN_img, top_low, top_high)
	testing.expectf(t, top_mean > 5 && top_cut_diff < 0.12 * top_mean + 2, "top-down frame-1 supersampling vs settled: diff %.2f of mean %.1f", top_cut_diff, top_mean)
	expect_clean(t, f.device)
}

// A still fog lit by three lamps, with shadows and without, that scatters
// forward, where each lamp gives a cell more or less by where the eye looks
// from: from the frame the lamps turn on, within a few frames each cell takes
// what each lamp gives it alone, added up (no lamp dropped, no light that
// leaks), and keeps it from frame to frame, with no light that comes and goes.
// A cell a wall hides holds no light, and takes it the frame the wall goes.
@(test)
fog_cells_take_what_each_light_gives_them_and_hold_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	gpu.scene_update(r, 0, {wall}, true)
	gpu.scene_set_environment(r, {}, {})
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.1, color = {1, 1, 1}, anisotropy = 0.6}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	poses := []mm.Transform{{position = {0, 0, -6}, rotation = 1, scale = {20, 20, 12}}}
	lamps := [3][3]f32{{-2, 1, -5}, {2.5, -0.5, -7}, {0.5, 2, -9}}
	FRAMES :: 40
	// A blackout can change the number of render units per nit between lamp runs.
	read_nits :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> [][4]f32 {
		grid := fog_grid_read(t, f)
		for &cell in grid {cell.rgb /= f.renderer.scene.light_scale}
		return grid
	}
	// The most a cell with a medium of a differs from b, against b.
	apart :: proc(a, b: [][4]f32) -> (worst: f32) {
		for cell, i in b {
			if a[i].a < 1 || cell.a < 1 || cell.g < 1e-3 {continue}
			worst = max(worst, linalg.max(linalg.abs(a[i].rgb - cell.rgb) / cell.rgb))
		}
		return
	}
	for shadowless in ([2]bool{false, true}) {
		alone: [3][][4]f32
		seen: [FRAMES][][4]f32
		// Each lamp alone, none, then the three, turned on together.
		for run in 0 ..= 4 {
			for len(r.scene.lights) > 0 {gpu.scene_light_remove(r, 0)}
			for lamp, i in lamps {
				if run == 3 || run < 3 && i != run {continue}
				gpu.scene_light_update(r, u32(len(r.scene.lights)), {position = lamp, color = {1, 0.9, 0.8}, intensity = 4 * math.PI, range = 12, radius = 0.05, indirect = 1, scattering = 1, shadowless = shadowless})
			}
			for frame in 0 ..< FRAMES {
				fog_frame(t, f, camera, 0, {haze}, places, poses, cut = frame == 0 && run < 4)
				if run < 4 && frame + 1 < FRAMES {continue}
				seen[frame] = read_nits(t, f)
				if seen[frame] == nil {return}
			}
			if run < 3 {alone[run] = seen[FRAMES - 1]}
		}
		sum := make([][4]f32, len(alone[0]), context.temp_allocator)
		lit := 0
		for &cell, i in sum {
			cell = {alone[0][i].r + alone[1][i].r + alone[2][i].r, alone[0][i].g + alone[1][i].g + alone[2][i].g, alone[0][i].b + alone[1][i].b + alone[2][i].b, alone[0][i].a}
			lit += int(cell.a >= 1 && cell.g >= 1e-3)
		}
		what := "without shadows" if shadowless else "with shadows"
		testing.expectf(t, lit > 1000, "%s: the lamps light %d cells", what, lit)
		settled := -1
		for k in 0 ..< FRAMES {
			if apart(seen[k], sum) < 0.03 {settled = k + 1;break}
		}
		testing.expectf(t, settled >= 0 && settled <= 4, "%s: a cell takes what each lamp gives it alone, added up, %d frames after they turn on (%.3f apart then, %.3f at last)", what, settled, apart(seen[0], sum), apart(seen[FRAMES - 1], sum))
		flicker: f32
		for k in FRAMES - 10 ..< FRAMES {flicker = max(flicker, apart(seen[k], seen[k - 1]))}
		testing.expectf(t, flicker < 0.01, "%s: a cell keeps its light from frame to frame, %.4f apart at most", what, flicker)
		// A wall just inside the fog over the left of the view, then gone.
		near := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({-25, 0, -2}, {50, 50, 0.1}), tint = {0, 0, 0}}
		gpu.scene_update(r, 0, {wall, near}, true)
		for _ in 0 ..< 8 {fog_frame(t, f, camera, 0, {haze}, places, poses)}
		hiding := read_nits(t, f)
		gpu.scene_update(r, 0, {wall}, true)
		fog_frame(t, f, camera, 0, {haze}, places, poses)
		shown := read_nits(t, f)
		if hiding == nil || shown == nil {return}
		hidden, unlit := 0, 0
		for cell, i in sum {
			if cell.a < 1 || cell.g < 1e-3 {continue}
			hidden += int(hiding[i].a == 0)
			unlit += int(shown[i].a < 1)
		}
		testing.expectf(t, hidden > 100, "%s: the cells behind the wall hold no light, %d of them", what, hidden)
		testing.expectf(t, unlit == 0 && apart(shown, sum) < 0.03, "%s: the frame the wall goes, each cell has its light: %d without, %.3f apart", what, unlit, apart(shown, sum))
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}

// A blue lamp and a red one, both with shadows, the red one shut in a box:
// the fog takes the light of the blue one alone, blue, however much of the
// light of both with nothing in the way is red; with the box open, both.
@(test)
fog_takes_the_colour_of_the_lamps_it_sees :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	shut := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({2, 0, -6}, {1, 1, 1}), tint = {0, 0, 0}}
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_light_update(r, 0, {position = {-2, 0, -6}, color = {0, 0, 1}, intensity = 4 * math.PI, range = 12, radius = 0.05, indirect = 1, scattering = 1})
	gpu.scene_light_update(r, 1, {position = {2, 0, -6}, color = {1, 0, 0}, intensity = 16 * math.PI, range = 12, radius = 0.05, indirect = 1, scattering = 1})
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.1, color = {1, 1, 1}, anisotropy = 0.6}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	poses := []mm.Transform{{position = {0, 0, -6}, rotation = 1, scale = {20, 20, 12}}}
	for shut_in in ([2]bool{true, false}) {
		gpu.scene_update(r, 0, {wall, shut} if shut_in else {wall}, true)
		for frame in 0 ..< 20 {fog_frame(t, f, camera, 0, {haze}, places, poses, cut = frame == 0)}
		cells := fog_grid_read(t, f)
		if cells == nil {return}
		light: [3]f32
		for cell in cells {
			if cell.a >= 1 {light += cell.rgb}
		}
		if !testing.expectf(t, light.b > 0, "the blue lamp lights the fog: %v", light) {continue}
		if shut_in {
			testing.expectf(t, light.r < 0.1 * light.b, "the fog takes no light of the lamp in the box: %v", light)
		} else {
			testing.expectf(t, light.r > light.b, "the fog takes the light of both lamps out of the box: %v", light)
		}
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}

// The lights an extension writes on the GPU (render.frame_dynamic_lights), as
// a pass of Simulate gives them from a buffer of the world.
@(private = "file")
Fog_Dynamic_Lights :: struct {
	lights: []gpu.Gpu_Light,
}

@(private = "file")
fog_dynamic_lights_pass :: proc(s: ^gpu.Stage_Pass, user: rawptr) {
	d := (^Fog_Dynamic_Lights)(user)
	desc := gpu.Extension_Buffer_Desc{name = "test dynamic lights", size = u64(1 + gpu.DYNAMIC_LIGHTS_MAX) * size_of(gpu.Gpu_Light)}
	if ok, _ := gpu.pass_buffer(s, 0, desc); !ok {return}
	header := gpu.Gpu_Light{position_range = {transmute(f32)u32(len(d.lights)), 0, 0, 0}}
	gpu.pass_buffer_write(s, desc, 0, &header, size_of(header))
	gpu.pass_buffer_write(s, desc, size_of(gpu.Gpu_Light), raw_data(d.lights), len(d.lights) * size_of(gpu.Gpu_Light))
	gpu.pass_dynamic_lights_copy(s, desc, 0, u32(len(d.lights)))
}

// The cells a lamp of particles reaches take its light and lose it as soon as
// it goes, also in the frame after the last that has it, and every cell is lit
// every frame: a glow the fog takes on shows in all of them at once.
@(test)
fog_cells_take_a_lamp_of_particles_and_a_glow_at_once :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	gpu.scene_update(r, 0, {wall}, true)
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_light_update(r, 0, {position = {0, 3, -6}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 40, radius = 0.05, indirect = 1, scattering = 1, shadowless = true})
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.1, color = {1, 1, 1}, anisotropy = 0.6}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}}
	poses := []mm.Transform{{position = {0, 0, -6}, rotation = 1, scale = {20, 20, 12}}}
	lamp :: proc(at: [3]f32) -> gpu.Gpu_Light {
		return {position_range = {at.x, at.y, at.z, 1.5}, color_intensity = {1, 0.5, 0.2, 40}, direction_cone = {0, 0, 0, gpu.GPU_LIGHT_POINT}, size = {0.05, 0, 0, 0}, axis = {0, 0, 0, gpu.light_shares(1, 1)}}
	}
	frames :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, haze: Fog_Volume, places: []volume.Volume, poses: []mm.Transform, lights: []gpu.Gpu_Light, count: int) -> [][4]f32 {
		for _ in 0 ..< count {
			d := Fog_Dynamic_Lights{lights = lights}
			if lights != nil {
				gpu.frame_dynamic_lights(&f.renderer, u32(len(lights)))
				gpu.frame_node(&f.renderer,{stage=.Simulate,name="fog dynamic lights pass",record=fog_dynamic_lights_pass,user=rawptr(&d)})
			}
			fog_frame(t, f, camera, 0, {haze}, places, poses)
		}
		return fog_grid_read(t, f)
	}
	// The cells a lamp lights, against the fog without it.
	reached :: proc(lit, dark: [][4]f32) -> (cells: [dynamic]int) {
		cells = make([dynamic]int, context.temp_allocator)
		for cell, i in lit {
			if cell.a >= 1 && dark[i].a >= 1 && cell.r > 1.2 * dark[i].r + 1e-3 {append(&cells, i)}
		}
		return
	}
	// The most a cell of `cells` differs from the fog without the lamp, against it.
	apart :: proc(seen, dark: [][4]f32, cells: []int) -> (worst: f32) {
		for i in cells {worst = max(worst, linalg.max(linalg.abs(seen[i].rgb - dark[i].rgb) / linalg.max(dark[i].rgb, 1e-3)))}
		return
	}
	dark := frames(t, f, camera, haze, places, poses, nil, 12)
	here, there := [1]gpu.Gpu_Light{lamp({-3, 0, -6})}, [1]gpu.Gpu_Light{lamp({3, 0, -6})}
	lit := frames(t, f, camera, haze, places, poses, here[:], 12)
	if dark == nil || lit == nil {return}
	near := reached(lit, dark)
	testing.expectf(t, len(near) > 20, "the lamp lights %d cells", len(near))
	moved := frames(t, f, camera, haze, places, poses, there[:], 1)
	if moved == nil {return}
	testing.expectf(t, apart(moved, dark, near[:]) < 0.05, "the frame the lamp moves away the cells it lit lose its light: %.3f apart", apart(moved, dark, near[:]))
	held := frames(t, f, camera, haze, places, poses, there[:], 12)
	glowing := haze
	glowing.glow = {0.5, 0.5, 0.5}
	changed := frames(t, f, camera, glowing, places, poses, there[:], 1)
	if held == nil || changed == nil {return}
	lit_cells, rose := 0, 0
	for cell, i in held {
		if cell.a < 1 || cell.g < 1e-3 {continue}
		lit_cells += 1
		rose += int(changed[i].a >= 1 && changed[i].g > cell.g * 1.001)
	}
	testing.expectf(t, lit_cells > 1000 && rose * 20 >= lit_cells * 19, "the frame a glow starts the cells take it: %d of %d", rose, lit_cells)
	far := reached(held, dark)
	gone := frames(t, f, camera, haze, places, poses, nil, 1)
	if gone == nil {return}
	testing.expectf(t, len(far) > 20 && apart(gone, dark, far[:]) < 0.05, "the frame after the last with the lamp the %d cells it lit lose its light: %.3f apart", len(far), apart(gone, dark, far[:]))
	expect_clean(t, f.device)
}

// Behind a bank of fog that lets through less than e^-6.9 of the light, the
// cells of a thin haze are not lit: a 0 from the first block past it, from the
// medium of this frame and whatever the frame before found; in front of it
// they are.
@(test)
fog_cells_behind_a_bank_the_eye_cannot_see_through_are_not_lit :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	gpu.scene_set_environment(&f.renderer, {}, {})
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.02, color = {1, 1, 1}}
	places := []volume.Volume{{shape = .Box, extents = {0.5, 0.5, 0.5}}, {shape = .Box, extents = {0.5, 0.5, 0.5}}}
	Case :: struct {
		name:   string,
		bank:   f32,  // 1/m, over the 2 m from 4 m to 6 m along the view
		behind: bool, // the cells past 12 m are lit
	}
	cases := []Case{{"a haze alone", 0, true}, {"a bank 0.5 thick", 0.5, true}, {"a bank 12 thick", 6, false}}
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h, d := int(grid.cells.x), int(grid.cells.y), int(grid.cells.z)
	slice_of :: proc(grid: gpu.Media_Grid, depth: f32) -> int {
		return int(f32(grid.cells.z) * math.log2(1 + depth / grid.scale) / math.log2(1 + grid.distance / grid.scale))
	}
	front, back := slice_of(grid, 3), slice_of(grid, 12) + 1
	for c in cases {
		bank := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = c.bank, color = {1, 1, 1}}
		poses := []mm.Transform{{position = {0, 0, -100}, rotation = 1, scale = {400, 400, 400}}, {position = {0, 0, -5}, rotation = 1, scale = {400, 400, 2}}}
		for frame in 0 ..< 3 {fog_frame(t, f, camera, f32(frame) / 60, {haze, bank}, places, poses, cut = frame == 0)}
		cells := fog_grid_read(t, f)
		if cells == nil {return}
		near_lit, far_lit, far_cells := 0, 0, 0
		for z in 0 ..< d {
			for y in h / 4 ..< h * 3 / 4 {
				for x in w / 4 ..< w * 3 / 4 {
					a := cells[(z * h + y) * w + x].a
					if z < front {near_lit += int(a >= 1)}
					if z >= back {far_cells += 1; far_lit += int(a > 0)}
				}
			}
		}
		testing.expectf(t, near_lit == front * (h * 3 / 4 - h / 4) * (w * 3 / 4 - w / 4), "%s: the cells in front of the bank are lit: %d", c.name, near_lit)
		testing.expectf(t, far_cells > 0 && (far_lit == far_cells) == c.behind && (far_lit == 0) == !c.behind, "%s: %d of %d cells past it are lit", c.name, far_lit, far_cells)
	}
	expect_clean(t, f.device)
}

// The light the shafts of the sun leave in the cells of a medium after a few frames under the bodies of
// media and the sun pattern the frame publishes (render.frame_media).
@(private = "file")
fog_shafts :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, medium: Medium, sea: []render.Media_Body, pattern: render.Media_Pattern = {}, consecutive := false) -> (sum: [3]f32) {
	for frame in 0 ..< (1 if consecutive else 6) {
		fog_clear(&f.state)
		testing.expect(t, medium_gpu(&f.state, medium))
		render.frame_media(&f.renderer, sea, pattern)
		fog_submit(&f.state, &f.app)
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, camera_cut = !consecutive && frame == 0}), f.renderer.error)
	}
	for cell in fog_grid_read(t, f) {if cell.a > 0 {sum += cell.rgb / cell.a}}
	return
}

// The shafts of the sun in a medium under a surface of water the frame publishes (render.frame_media): the
// sun goes down refracted by the surface, on a shorter way than unbent, so more of it reaches the cells;
// each colour fades by the loss of the water; its way starts at the surface, so one 2 m higher dims it as
// 2 m more of water would; with no water published the sun lights it whole.
@(test)
fog_shafts_under_a_surface_bend_fade_by_colour_and_start_at_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, -12, -6}, {200, 1, 200}), tint = {0, 0, 0}}}, true)
	gpu.scene_set_environment(r, {direction = linalg.normalize([3]f32{0.77, 0.64, 0}), color = {1, 1, 1}, illuminance = 3 * math.PI, enabled = true, indirect = 1, scattering = 1}, {})
	camera := gpu.Camera{position = {0, -2, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	box := mm.Transform{position = {0, -5, -6}, rotation = 1, scale = {40, 10, 30}} // its top at y = 0
	water := Medium{box = box, density = 0.1, color = {1, 1, 1}, anisotropy = 0, carved = true, sun_only = true}
	grey := render.Media_Body{to_box = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}, shape = .Plane, ior = 1.333, loss = {0.2, 0.2, 0.2}}
	// A surface of the index of the air: the sun goes on unbent, and none of it is reflected.
	unbending := grey
	unbending.ior = 1
	coloured := grey
	coloured.loss = {0.4, 0.1, 0.05}
	high := grey
	high.still = 2
	dry := fog_shafts(t, f, camera, water, nil)
	plain := fog_shafts(t, f, camera, water, {grey})
	unbent := fog_shafts(t, f, camera, water, {unbending})
	tinted := fog_shafts(t, f, camera, water, {coloured})
	deeper := fog_shafts(t, f, camera, water, {high})
	testing.expectf(t, plain.g > 0 && plain.g < 0.8 * dry.g, "the water dims the sun that lights the medium: %v, without it %v", plain, dry)
	testing.expectf(t, unbent.g > 0 && plain.g > 1.08 * unbent.g,
		"the sun bent down crosses less water: %v, unbent %v", plain.g, unbent.g)
	testing.expectf(t, tinted.r / tinted.b < 0.5 * plain.r / plain.b, "red fades faster than blue: %v, grey %v", tinted, plain)
	testing.expectf(t, deeper.g < 0.8 * plain.g && deeper.g > 0.4 * plain.g, "from a surface 2 m higher it crosses more: %v, %v", deeper.g, plain.g)
	// The water dims both the light and its contribution to the phase. Even
	// many attenuation lengths away, positive sunlight cannot darken a cell.
	lit_water := water
	lit_water.glass, lit_water.anisotropy, lit_water.shade = true, 0.6, {0.2, 0.2, 0.2}
	lit := fog_shafts(t, f, camera, lit_water, {grey})
	least := f32(0)
	for cell in fog_grid_read(t, f) {least = min(least, cell.r, cell.g, cell.b)}
	testing.expectf(t, lit.g > 0 && least >= 0, "underwater light %v, darkest channel %v", lit, least)
	expect_clean(t, f.device)
}

// At every depth the sun is at half power near x = 0 and one and a half near x = 2 m.
// The sampler repeats at the join of columns 3 and 0.
@(private = "file")
striped_pattern :: proc(
	t: ^testing.T, f: ^Gpu_Fixture, levels: u32 = 1,
) -> (planes: [2]gpu.Texture_Handle, ok: bool) {
	texels: [4 * 4][4]f16
	for &texel, i in texels {
		x := i % 4
		texel = 0.5 if x == 0 || x == 3 else 1.5
	}
	for &plane, i in planes {
		name := "test sun pattern" if i == 0 else "test sun pattern deepest"
		plane, ok = gpu.texture_add_dynamic(&f.renderer, 4, 4, .RGBA16F, false, name,
			mem.slice_data_cast([]u8, texels[:]), levels = levels)
		if !testing.expect(t, ok, f.renderer.error) {return}
	}
	return
}

// The scene of the shafts under a pattern: a sun straight down onto a grey floor 11.5 m under the still
// surface of the water at y = 0, and a medium in the water from that surface 10 m down.
@(private = "file")
pattern_scene :: proc(f: ^Gpu_Fixture) -> (camera: gpu.Camera, water: Medium) {
	gpu.scene_update(&f.renderer, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, -12, -6}, {200, 1, 200}), tint = {0.5, 0.5, 0.5}}}, true)
	gpu.scene_set_environment(&f.renderer, {direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, scattering = 1}, {})
	// Look down one column of water. Its full width at the floor is less than
	// the metre over which the texture reads one value, even with linear filtering.
	camera = gpu.Camera{
		position = {0, -2, -6}, forward = {0, -1, -0.001}, up = {0, 0, -1},
		fov_y = 2, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE,
	}
	water = Medium{box = {position = {0, -5, -6}, rotation = 1, scale = {40, 10, 30}}, density = 0.1, color = {1, 1, 1}, anisotropy = 0, carved = true, sun_only = true}
	return
}

@(private = "file")
SEA :: render.Media_Body{to_box = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}, shape = .Plane, ior = 1.333, loss = {0.05, 0.05, 0.05}, diffuse_share = 1}

// Tag the base and lower levels with different intensities. A cell wider than
// a repeat sees only the coarse level, while the floor still reads level zero.
@(test)
wide_shafts_filter_the_pattern_without_blurring_the_floor :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	camera, water := pattern_scene(f)
	camera.fov_y = 20 // Even the nearest cell spans more than the 1 mm repeat across the view.
	sea := []render.Media_Body{SEA}
	base: [4][4]f16
	for &p in base {p = 0.5}
	coarse := [4]f16{1, 1, 1, 1}
	handle, ok := gpu.texture_add_dynamic(&f.renderer, 2, 2, .RGBA16F, false, "shaft levels", levels = 2)
	if !testing.expect(t, ok, f.renderer.error) {return}
	texture := f.renderer.textures.textures[handle - 1]
	if !testing.expect(t, rhi.texture_upload_levels(f.device, texture,
		{mem.slice_to_bytes(base[:]), mem.slice_to_bytes(coarse[:])}), rhi.device_error(f.device)) {return}
	pattern := render.Media_Pattern{planes = {handle, handle}, depths = {1, 2, 4, 8, 16}, side = 0.001, strength = 1}
	floor := floor_lit(t, f, camera, sea, {})
	lit := floor_lit(t, f, camera, sea, pattern)
	plain := fog_shafts(t, f, camera, water, sea).g
	filtered := fog_shafts(t, f, camera, water, sea, pattern).g
	testing.expectf(t, floor > 0 && abs(lit / floor - 0.5) < 0.03, "floor %v of %v", lit, floor)
	testing.expectf(t, plain > 0 && abs(filtered / plain - 1) < 0.03, "shafts %v of %v", filtered, plain)
	expect_clean(t, f.device)
}

// Stripes running down the view stay sharp across it even in long depth slices.
// A small camera step moves the pattern continuously through the same cells.
@(test)
shaft_contrast_survives_long_slices :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	camera, water := pattern_scene(f)
	camera.position, camera.forward, camera.up, camera.fov_y = {0, -6, 0}, {0, 0, -1}, {0, 1, 0}, 8
	water.box = {position = {0, -6, -30}, rotation = 1, scale = {50, 12, 80}}
	handle, ok := gpu.texture_add_dynamic(&f.renderer, 2, 2, .RGBA16F, false, "shaft stripes", levels = 2)
	if !testing.expect(t, ok, f.renderer.error) {return}
	texture := f.renderer.textures.textures[handle - 1]
	base: [4][4]f16
	for &p, i in base {p = 0.25 if i % 2 == 0 else 1.75}
	mean := [4]f16{1, 1, 1, 1}
	if !testing.expect(t, rhi.texture_upload_levels(f.device, texture,
		{mem.slice_to_bytes(base[:]), mem.slice_to_bytes(mean[:])}), rhi.device_error(f.device)) {return}
	pattern := render.Media_Pattern{planes = {handle, handle}, depths = {1, 2, 4, 8, 16}, side = 2, strength = 1}
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h := int(grid.cells.x), int(grid.cells.y)
	previous: [][4]f32
	for frame in 0 ..< 4 {
		camera.position.xz += [2]f32{0.025, -0.1}
		fog_shafts(t, f, camera, water, {SEA}, pattern, consecutive = frame > 0)
		cells := fog_grid_read(t, f)
		if !testing.expect(t, len(cells) >= w*h*int(grid.cells.z)) {return}
		for distance in ([3]f32{6, 22, 42}) {
			z := 0
			for slice_depth(grid, f32(z + 1)) < distance {z += 1}
			first := (z*h + h/2)*w
			low, high, change := max(f32), f32(0), f32(0)
			for i in first ..< first+w {
				v := cells[i].g
				low, high = min(low, v), max(high, v)
				if frame > 0 {change = max(change, abs(previous[i].g - v))}
			}
			testing.expectf(t, high > 0 && low > 0.55*high && low < 0.8*high && change < 0.06*high,
				"at %v m, range %v..%v, frame change %v", distance, low, high, change)
		}
		previous = cells
	}
	expect_clean(t, f.device)
}

// A moving focus can change in one frame even when the camera and shadows stand still.
@(test)
animated_shafts_take_the_current_pattern :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	planes, ok := striped_pattern(t, f)
	if !ok {return}
	camera, water := pattern_scene(f)
	pattern := render.Media_Pattern{planes = planes, depths = {1, 2, 4, 8, 16}, side = 4, strength = 1}
	sea := []render.Media_Body{SEA}
	plain := fog_shafts(t, f, camera, water, sea).g
	dim := fog_shafts(t, f, camera, water, sea, pattern, consecutive = true).g
	back := fog_shafts(t, f, camera, water, sea, {}, consecutive = true).g
	testing.expectf(t, plain > 0 && abs(dim / plain - 0.82) < 0.03 && abs(back / plain - 1) < 0.03,
		"one frame in and out of the stripe: %v -> %v -> %v", plain, dim, back)
	expect_clean(t, f.device)
}

// The shafts of the sun in a medium under the water take the sun pattern of that water, the body the
// pattern lies under: a dark stripe dims the shafts; the same pattern of another body of the frame
// (a pool far away) leaves them as without one.
@(test)
fog_under_a_water_takes_the_sun_pattern_of_that_water :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	planes, ok := striped_pattern(t, f)
	if !ok {return}
	camera, water := pattern_scene(f)
	pool := SEA
	pool.shape, pool.to_box = .Box, {{0.1, 0, 0, -50}, {0, 0.1, 0, 0.5}, {0, 0, 0.1, 0}} // 10 m across around (500, -5, 0)
	bodies := []render.Media_Body{pool, SEA}
	pattern := render.Media_Pattern{planes = planes, depths = {1, 2, 4, 8, 16}, side = 4, strength = 1}
	plain := fog_shafts(t, f, camera, water, bodies)
	pattern.body = 1
	own := fog_shafts(t, f, camera, water, bodies, pattern)
	pattern.body = 0
	other := fog_shafts(t, f, camera, water, bodies, pattern)
	testing.expectf(t, plain.g > 0, "the sun lights the medium: %v", plain)
	testing.expectf(t, abs(own.g / plain.g - 0.82) < 0.03, "the pattern of its water dims the shafts: %v of %v", own.g, plain.g)
	testing.expectf(t, abs(other.g - plain.g) < 0.01 * plain.g, "the pattern of another body leaves them: %v of %v", other.g, plain.g)
	expect_clean(t, f.device)
}

// The lit floor where the middle of the view shows it, in linear light, after a few frames under the bodies
// of media and the sun pattern the frame publishes, with no medium of the fog.
@(private = "file")
floor_lit :: proc(
	t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera,
	sea: []render.Media_Body, pattern: render.Media_Pattern,
) -> f32 {
	for frame in 0 ..< 3 {
		fog_clear(&f.state)
		render.frame_media(&f.renderer, sea, pattern)
		fog_submit(&f.state, &f.app)
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, camera_cut = frame == 0}), f.renderer.error)
	}
	image, ok := capture(t, f)
	if !ok {return 0}
	defer delete(image.pixels)
	return gray_linear(f32(image.pixels[(HEIGHT / 2 * image.width + WIDTH / 2) * 4 + 1]))
}

// With the sun overhead, both the floor and the water above it must follow
// the stripe of the pattern at their x. Keeping the shafts even spares only them.
@(test)
the_floor_and_the_shafts_over_it_read_one_sun_pattern :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	planes, ok := striped_pattern(t, f)
	if !ok {return}
	camera, water := pattern_scene(f)
	sea := []render.Media_Body{SEA}
	pattern := render.Media_Pattern{planes = planes, depths = {1, 2, 4, 8, 16}, side = 4, strength = 1.6}
	// The extra levels start black. Any leakage into the floor changes its value.
	mipped := pattern
	mipped.planes, ok = striped_pattern(t, f, levels = 3)
	if !ok {return}
	even := pattern
	even.shafts_even = true
	for x in ([2]f32{0, 2}) {
		camera.position.x = x
		want := f32(0.5) if x == 0 else f32(1.8)
		want_shaft := f32(0.82) if x == 0 else f32(1.18)
		floor := floor_lit(t, f, camera, sea, {})
		shafts := fog_shafts(t, f, camera, water, sea).g
		if !testing.expectf(t, floor > 0.01 && shafts > 0,
			"at x=%v the sun lights the floor and the medium: %v, %v", x, floor, shafts) {return}
		lit := floor_lit(t, f, camera, sea, pattern) / floor
		testing.expect_value(t, floor_lit(t, f, camera, sea, mipped) / floor, lit)
		through := fog_shafts(t, f, camera, water, sea, pattern).g / shafts
		testing.expectf(t, abs(lit - want) < 0.03,
			"at x=%v the floor takes %v of the sun, expected %v", x, lit, want)
		testing.expectf(t, abs(through - want_shaft) < 0.03,
			"at x=%v the shafts take %v of the sun, the floor %v", x, through, lit)
		if x == 0 {
			lit_even := floor_lit(t, f, camera, sea, even) / floor
			through_even := fog_shafts(t, f, camera, water, sea, even).g / shafts
			testing.expectf(t, abs(lit_even - want) < 0.03,
				"with even shafts the floor still takes the pattern: %v", lit_even)
			testing.expectf(t, abs(through_even - 1) < 0.01,
				"even shafts take all the sun: %v", through_even)
		}
	}
	expect_clean(t, f.device)
}

// Exposed scene-linear gray of an encoded gray, back through sRGB and PBR
// Neutral below its highlights.
@(private = "file")
gray_linear :: proc(encoded: f32) -> f32 {
	c := encoded / 255
	shown := c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
	return shown + 0.04 >= 0.08 ? shown + 0.04 : math.sqrt(shown / 6.25)
}

// Looking at a black wall 60 m away through a uniform fog that glows with no
// light: what shows is its glow times the share it stops, 1 - e^(-density * 60),
// against the glow of a fog too thick to see through.
@(test)
a_fog_lets_through_what_its_density_says :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -60.5}, {800, 800, 1}), tint = {0, 0, 0}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	places := []volume.Volume{volume.box({300, 300, 250})}
	poses := []mm.Transform{{position = {0, 0, -150}, rotation = 1, scale = 1}}
	densities := [3]f32{1, 0.01, 0.004}
	shown: [len(densities)]f32
	for density, k in densities {
		fogs := []Fog_Volume{{sun_scale = 1, ambient_scale = 1, density = density, glow = {0.4, 0.4, 0.4}}}
		for i in 0 ..< 30 {fog_frame(t, f, camera, f32(i) / 60, fogs, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		defer delete(image.pixels)
		shown[k] = gray_linear(f32(image.pixels[(HEIGHT / 2 * image.width + WIDTH / 2) * 4 + 1]))
	}
	for k in 1 ..< len(densities) {
		through := 1 - shown[k] / shown[0]
		expected := math.exp(-densities[k] * 60)
		testing.expectf(t, abs(through - expected) < 0.03, "density %v over 60 m lets through %v, not %v (glow seen %v)", densities[k], through, expected, shown)
	}
	expect_clean(t, f.device)
}

// A fog in a round volume stops the light over the stretch of the view inside it, near and past the grid,
// also as the last of more volumes than one word of their set tells apart.
@(test)
a_fog_in_a_round_volume_stops_the_stretch_inside_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -400}, {2000, 2000, 1}), tint = {0, 0, 0}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	lying := mm.quat_axis_angle({1, 0, 0}, mm.PI / 2) // its up along the view
	Case :: struct {name: string, place: volume.Volume, pose: mm.Transform, before: int, metres, density: f32}
	cases := [?]Case{
		{"a box that stops all of it", volume.box({100, 100, 100}), {{0, 0, -101}, 1, 1}, 0, 1000, 5},
		{"a ball", volume.sphere(10), {{0, 6, -40}, 1, 1}, 0, 16, 0.05},
		{"a capsule along the view", volume.capsule(5, 10), {{0, 0, -40}, lying, 1}, 0, 30, 0.05},
		{"a capsule across it", volume.capsule(10, 30), {{0, 6, -40}, mm.quat_axis_angle({0, 0, 1}, mm.PI / 2), 1}, 0, 16, 0.05},
		{"a cylinder along the view", volume.cylinder(5, 10), {{0, 0, -40}, lying, 1}, 0, 20, 0.05},
		{"a ball after forty others", volume.sphere(10), {{0, 6, -40}, 1, 1}, 40, 16, 0.05},
		// Many columns of the grid wide there, which the filter between them blurs.
		{"a ball past the grid", volume.sphere(80), {{0, 0, -260}, 1, 1}, 0, 160, 0.01},
	}
	shown: [len(cases)]f32
	for c, k in cases {
		fogs := make([]Fog_Volume, c.before + 1, context.temp_allocator)
		places, poses := make([]volume.Volume, len(fogs), context.temp_allocator), make([]mm.Transform, len(fogs), context.temp_allocator)
		for i in 0 ..< c.before {
			// The others in sight, at the edges of the image.
			fogs[i] = {density = 0.05, sun_scale = 1, ambient_scale = 1}
			places[i], poses[i] = volume.sphere(0.5), {{-14 + 0.5 * f32(i % 8), 8 - 0.5 * f32(i / 8), -20}, 1, 1}
		}
		fogs[c.before] = {density = c.density, glow = {0.4, 0.4, 0.4}, sun_scale = 1, ambient_scale = 1}
		places[c.before], poses[c.before] = c.place, c.pose
		for i in 0 ..< 30 {fog_frame(t, f, camera, f32(i) / 60, fogs, places, poses, cut = i == 0)}
		image, ok := capture(t, f)
		if !ok {return}
		defer delete(image.pixels)
		shown[k] = gray_linear(f32(image.pixels[(HEIGHT / 2 * image.width + WIDTH / 2) * 4 + 1]))
		if k == 0 {continue}
		stopped, expected := shown[k] / shown[0], 1 - math.exp(-c.density * c.metres)
		testing.expectf(t, abs(stopped - expected) < 0.05, "%s: %v of the light stopped over %v m, not %v", c.name, stopped, c.metres, expected)
	}
	expect_clean(t, f.device)
}

// In the volume of a cave no sun and no light around reach the fog of the world, near and past the grid; a
// lamp in it shows as it does outside.
@(test)
a_cave_keeps_the_day_out_of_its_fog_and_not_its_lamps :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	Case :: struct {name: string, sun, sky: f32, lamp, far: bool, sun_scale, around_scale, kept: f32}
	for c in ([]Case{
		{"the sun", 2 * math.PI, 0, false, false, 0, 1, 0},
		{"half the sun", 2 * math.PI, 0, false, false, 0.5, 1, 0.5},
		{"the sky", 0, 0.5, false, false, 1, 0, 0},
		{"the sky, the sun kept out", 0, 0.5, false, false, 0, 1, 1},
		{"a lamp", 0, 0, true, false, 0, 0, 1},
		{"the sun past the grid", 2 * math.PI, 0, false, true, 0, 1, 0},
		{"the sky past the grid", 0, 0.5, false, true, 1, 0, 0},
	}) {
		away := f32(200) if c.far else 0
		wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30 - 2 * away}, {2000, 2000, 1}), tint = {0, 0, 0}}
		gpu.scene_update(r, 0, {wall}, true)
		gpu.scene_set_environment(r, {direction = linalg.normalize([3]f32{0.6, 0.5, 0.3}), color = {1, 1, 1}, illuminance = c.sun, enabled = c.sun > 0, indirect = 1, scattering = 1}, {sky = c.sky})
		if c.lamp {
			gpu.scene_light_update(r, 0, {position = {0, 0, -6}, color = {1, 1, 1}, intensity = 6 * math.PI, range = 20, radius = 0.05, indirect = 1, scattering = 1})
		} else if len(r.scene.lights) > 0 {gpu.scene_light_remove(r, 0)}
		camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
		haze := Fog_Volume{density = 0.1, color = {1, 1, 1}, sun_scale = 1, ambient_scale = 1}
		open := Fog_Volume{sun_scale = 1, ambient_scale = 1, zone = {mode = .Add, priority = 1}}
		cave := open
		cave.sun_scale, cave.ambient_scale = c.sun_scale, c.around_scale
		at := mm.Transform{{0, 0, -6 - away}, 1, 1}
		light: [2]f32
		for &seen, i in light {
			for frame in 0 ..< 20 {
				fog_frame(t, f, camera, f32(frame) / 60, {haze, cave if i == 1 else open}, {volume.box({30, 30, 4}), volume.capsule(60, 100)}, {at, at}, cut = frame == 0)
			}
			image, ok := capture(t, f)
			if !ok {return}
			mean := channels(image, {WIDTH / 2 - 8, HEIGHT / 2 - 8}, {WIDTH / 2 + 8, HEIGHT / 2 + 8})
			delete(image.pixels)
			seen = gray_linear(mean.g)
		}
		testing.expectf(t, light[0] > 0.01, "%s lights the fog outside a cave: %v", c.name, light[0])
		testing.expectf(t, abs(light[1] / light[0] - c.kept) < 0.08, "%s: %v of it in the cave, not %v", c.name, light[1] / light[0], c.kept)
	}
	expect_clean(t, f.device)
}

// The words of the blocks of the grid (fog_cells.slang FOG_BLOCK_*) that have all of some bits, as the last frame left them.
@(private = "file")
fog_blocks_with :: proc(t: ^testing.T, f: ^Gpu_Fixture, bits: u32) -> (count: int) {
	rhi.device_wait_idle(f.device)
	resource := gpu.resource_declare(&f.renderer, "fog blocks")
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	for entry in f.renderer.main.extension_textures {
		if entry.resource != resource {continue}
		words := make([]u32, int(entry.desc.width * entry.desc.height * entry.desc.depth), context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, entry.textures[0], mem.slice_to_bytes(words)), rhi.device_error(f.device)) {return}
		for word in words[:int(entry.desc.width * entry.desc.height * ((grid.cells.z + BLOCK - 1) / BLOCK))] {count += int(word & bits == bits)}
		return
	}
	testing.expect(t, false, "missing fog blocks")
	return
}

// The depth along the view of slice coordinate s of the grid, metres.
@(private = "file")
slice_depth :: proc(grid: gpu.Media_Grid, s: f32) -> f32 {
	return grid.scale * (math.pow(1 + grid.distance / grid.scale, s / f32(grid.cells.z)) - 1)
}

// A spotlight with shadows that turns lights every cell its cone holds, the
// frame it gets there, and none well out of it; only the blocks its cone may
// reach take its rays, fewer than those a lamp of the same range does.
@(test)
a_turning_spotlight_lights_its_whole_cone_and_asks_no_rays_out_of_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -30}, {200, 200, 1}), tint = {0, 0, 0}}
	gpu.scene_update(r, 0, {wall}, true)
	gpu.scene_set_environment(r, {}, {})
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 200, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.05, color = {1, 1, 1}}
	places := []volume.Volume{volume.box({0.5, 0.5, 0.5})}
	poses := []mm.Transform{{position = {0, 0, -12}, rotation = 1, scale = {60, 60, 23}}}
	at := [3]f32{0.4, -0.3, -10}
	RANGE, CONE :: f32(8), f32(0.4)
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h, d := int(grid.cells.x), int(grid.cells.y), int(grid.cells.z)
	lamp := gpu.Light_Desc{position = at, color = 1, intensity = 400, range = RANGE, radius = 0.05, indirect = 1, scattering = 1}
	gpu.scene_light_update(r, 0, lamp)
	for i in 0 ..< 2 {fog_frame(t, f, camera, 0, {haze}, places, poses, cut = i == 0)}
	round := fog_blocks_with(t, f, 1 | 2)
	testing.expect(t, round > 0, "a lamp asks for rays")
	lamp.cone, lamp.inner = CONE, 0.5
	STEPS :: 16
	for step in 0 ..< STEPS {
		turn := f32(step) * math.TAU / STEPS
		axis := linalg.normalize([3]f32{math.cos(turn), 0.6 * math.sin(3 * turn), math.sin(turn)})
		lamp.direction = axis
		gpu.scene_light_update(r, 0, lamp)
		fog_frame(t, f, camera, 0, {haze}, places, poses)
		cells := fog_grid_read(t, f)
		if cells == nil {return}
		inside, dark, leaked := 0, 0, 0
		tan := math.tan(f32(math.PI / 6))
		for z in 0 ..< d {
			depth := slice_depth(grid, f32(z) + 0.5)
			for y in 0 ..< h {
				for x in 0 ..< w {
					across := [2]f32{2 * (f32(x) + 0.5) / f32(w) - 1, 1 - 2 * (f32(y) + 0.5) / f32(h)}
					away := [3]f32{across.x * tan * f32(WIDTH) / HEIGHT * depth, across.y * tan * depth, -depth} - at
					distance := linalg.length(away)
					if distance < 0.5 || distance > 0.9 * RANGE {continue}
					angle := math.acos(clamp(linalg.dot(away / distance, axis), -1, 1))
					cell := cells[(z * h + y) * w + x]
					if angle < 0.9 * CONE {inside += 1; dark += int(cell.a < 1 || !(cell.g > 0))}
					if angle > 2 * CONE {leaked += int(cell.g > 0)}
				}
			}
		}
		testing.expectf(t, inside > 20 && dark == 0, "step %d: %d of the %d cells in the cone are dark", step, dark, inside)
		testing.expectf(t, leaked == 0, "step %d: %d cells out of the cone are lit", step, leaked)
		asked := fog_blocks_with(t, f, 1 | 2)
		testing.expectf(t, asked > 0 && 2 * asked < round, "step %d: %d blocks ask for its rays, %d those of a lamp of its range", step, asked, round)
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}

// Past a wall every slice of the media holds what the last seen one does, also
// those past the grid, whatever fog there is behind it; the frame the wall
// goes, the image is the one it settles on, with no halo.
@(test)
the_media_stop_at_a_wall_and_come_back_whole_when_it_goes :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	back := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -400}, {2000, 2000, 1}), tint = {0, 0, 0}}
	wall := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 0, -10}, {200, 200, 1}), tint = {0, 0, 0}}
	// The left half of the view, whose edge shows what is behind.
	half := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({-100, 0, -10}, {200, 200, 1}), tint = {0, 0, 0}}
	gpu.scene_set_environment(r, {direction = linalg.normalize([3]f32{0.3, 0.9, 0.2}), color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {})
	gpu.scene_light_update(r, 0, {position = {2, 1, -14}, color = {1, 0.5, 0.2}, intensity = 200, range = 12, radius = 0.05, indirect = 1, scattering = 1})
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 1000, exposure = gpu.UNIT_EXPOSURE}
	haze := Fog_Volume{sun_scale = 1, ambient_scale = 1, density = 0.01, color = {1, 1, 1}, anisotropy = 0.4}
	places := []volume.Volume{volume.box({0.5, 0.5, 0.5})}
	poses := []mm.Transform{{position = {0, 0, -195}, rotation = 1, scale = {2000, 2000, 400}}}
	grid := gpu.media_grid(WIDTH, HEIGHT, MEDIA)
	w, h, d := int(grid.cells.x), int(grid.cells.y), int(grid.cells.z + grid.cells.w)
	gpu.scene_update(r, 0, {back, wall}, true)
	for i in 0 ..< 4 {fog_frame(t, f, camera, 0, {haze}, places, poses, cut = i == 0)}
	media := fog_grid_read(t, f, of = .Media)
	if media == nil {return}
	first := 0
	for slice_depth(grid, f32(first - 1)) <= 9.6 {first += 1}
	apart, fogged := 0, 0
	for i in 0 ..< w * h {
		held := media[(first - 1) * w * h + i]
		fogged += int(held.a < 1 && held.g > 0)
		for z in first ..< d {apart += int(media[z * w * h + i] != held)}
	}
	testing.expectf(t, first < int(grid.cells.z) && fogged == w * h && apart == 0, "%d cells past the wall differ from the last seen, %d of %d columns hold fog", apart, fogged, w * h)
	for cover in ([2]gpu.Instance_Desc{wall, half}) {
		gpu.scene_update(r, 0, {back, cover}, true)
		for _ in 0 ..< 12 {fog_frame(t, f, camera, 0, {haze}, places, poses)}
		gpu.scene_update(r, 0, {back}, true)
		fog_frame(t, f, camera, 0, {haze}, places, poses)
		shown, ok := capture(t, f)
		if !ok {return}
		for _ in 0 ..< 24 {fog_frame(t, f, camera, 0, {haze}, places, poses)}
		settled, settled_ok := capture(t, f)
		if !settled_ok {return}
		worst: f32
		for y in 0 ..< HEIGHT {
			for x in 0 ..< WIDTH {worst = max(worst, abs(luma(shown, x, y) - luma(settled, x, y)))}
		}
		mean := block(settled, {0, 0}, {WIDTH, HEIGHT})
		testing.expectf(t, mean > 10 && worst < 0.05 * mean + 2, "the frame the wall goes, a pixel is %.1f of 255 from where it settles, over a mean of %.1f", worst, mean)
		delete(shown.pixels)
		delete(settled.pixels)
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}
