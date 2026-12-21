package lens

import "core:fmt"
import "core:math/linalg"
import "core:path/filepath"
import "core:testing"
import render "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"

// The passes of the plugin on the GPU, with the shaders of the engine and the
// stages of the plugin: a generation into .mirai/tmp of the engine, which the
// tests after the first find up to date.

@(private = "file")
ROOT :: #directory + "/../../.."

@(private = "file")
WIDTH :: 256
@(private = "file")
HEIGHT :: 160

@(private = "file")
Gpu_Fixture :: struct {
	device:   ^rhi.Device,
	renderer: gpu.Renderer,
	assets:   host.Assets,
	cube:     gpu.Mesh_Handle,
	state:    Lens_Gpu,
}

@(private = "file")
gpu_fixture_init :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> bool {
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	// mirai test generates them: cook is not shipped, and the game compiles its test files.
	loaded, problem := gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/lens", root))
	if !testing.expect(t, problem == "", problem) {return false}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return false
	}
	f.device = device
	settings := gpu.DEFAULT_SETTINGS
	settings.taa = false
	if !testing.expect(t, gpu.renderer_init(&f.renderer, {device = device, width = WIDTH, height = HEIGHT, settings = settings, shaders = &loaded}), f.renderer.error) {return false}
	folder := base.test_folder(t, "lens-gpu")
	if folder == "" || !testing.expect(t, host.assets_init(&f.assets, {root = folder, renderer = &f.renderer})) {return false}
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
}

// One frame of the view through a lens; without one, the lens draws nothing.
@(private = "file")
lens_frame :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, l: Maybe(Lens), cut: bool) {
	f.state.views = {}
	if l, has := l.?; has {
		f.state.views[0] = {lens = l, used = true}
		shaders := LENS_SHADERS
		for &pipeline, pass in f.state.pipelines {
			pipeline = render.stage_pipeline(&f.renderer, {stage = .Post, shader = shaders[pass], name = shaders[pass]})
			if !testing.expectf(t, pipeline != 0, "pipeline %s", shaders[pass]) {return}
		}
		testing.expect(t, lens_node(&f.renderer, &f.state))
	}
	testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, camera_cut = cut}), f.renderer.error)
}

@(private = "file")
row_luma :: proc(pixels: []u8, x, y: int) -> f32 {
	i := (y * WIDTH + x) * 4
	return 0.2126 * f32(pixels[i]) + 0.7152 * f32(pixels[i + 1]) + 0.0722 * f32(pixels[i + 2])
}

// A lit cube on a black sky through a lens with bloom: the chain of levels
// down and up writes each mip while it samples the one beside it, without a
// validation error or a hazard, and the light spreads past the edge of the
// cube onto the sky around it.
@(test)
bloom_spreads_the_light_past_what_is_bright_without_validation_errors :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = linalg.normalize([3]f32{0.2, 0.4, 1}), color = {1, 1, 1}, illuminance = 20, enabled = true}, {})
	m: matrix[4, 4]f32 = 1
	m[2, 3] = -5
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = m, tint = {1, 1, 1}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	sky: [2]f32
	for bloom, at in ([2]Maybe(Lens){nil, Lens{bloom = 0.3, focus = 10, sensor = 0.024}}) {
		for i in 0 ..< 4 {lens_frame(t, f, camera, bloom, i == 0)}
		rhi.device_wait_idle(f.device)
		pixels, w, _, captured := gpu.renderer_capture(r)
		if !testing.expect(t, captured && w == WIDTH, r.error) {return}
		defer delete(pixels)
		// The cube spans the middle fifth of the height; the sky a few pixels above its top edge.
		for x in WIDTH / 2 - 8 ..< WIDTH / 2 + 8 {sky[at] += row_luma(pixels, x, HEIGHT / 2 - 34) / 16}
	}
	testing.expectf(t, sky[1] > sky[0] + 2, "the bloom lights the sky beside the cube: %.1f without, %.1f with", sky[0], sky[1])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// The depth of field blurs the image before the temporal resolve, at the size
// the view draws (the Blended stage): the cube far past the focus spreads onto
// the sky a few pixels above it, within the largest circle (COC_MAX of the
// height, 3.2 pixels here), which stays black while the lens is sharp.
@(test)
the_depth_of_field_blurs_the_image_before_the_resolve :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = linalg.normalize([3]f32{0.2, 0.4, 1}), color = {1, 1, 1}, illuminance = 20, enabled = true}, {})
	m: matrix[4, 4]f32 = 1
	m[2, 3] = -5
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = m, tint = {1, 1, 1}}}, true)
	camera := gpu.Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, exposure = gpu.UNIT_EXPOSURE}
	// Sharp, with a faint vignette that keeps the lens on; then out of focus.
	lenses := [2]Lens{{focus = 10, sensor = 0.024, vignette = 0.01}, {depth_of_field = true, focus = 0.5, sensor = 0.024}}
	sky: [2]f32
	for l, at in lenses {
		for i in 0 ..< 4 {
			if i == 0 {
				f.state.views[0] = {lens = l, used = true}
				testing.expect(t, lens_node(r, &f.state))
				blended := false
				for node in r.nodes[:r.node_count] {blended ||= node.stage == .Blended}
				testing.expect(t, blended, "the lens asks for a node before the resolve")
			}
			lens_frame(t, f, camera, l, i == 0)
		}
		rhi.device_wait_idle(f.device)
		pixels, w, _, captured := gpu.renderer_capture(r)
		if !testing.expect(t, captured && w == WIDTH, r.error) {return}
		defer delete(pixels)
		// The cube spans rows 66 to 94; two above its top edge.
		for x in WIDTH / 2 - 8 ..< WIDTH / 2 + 8 {sky[at] += row_luma(pixels, x, HEIGHT / 2 - 16) / 16}
	}
	testing.expectf(t, sky[1] > sky[0] + 2, "the blur lights the sky beside the cube: %.1f sharp, %.1f out of focus", sky[0], sky[1])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}
